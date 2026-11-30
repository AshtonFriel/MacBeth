# Handoff: Backend D3D9→Metal via `mtld3d` (Etapas 1, 2 e 3)

Data: 2026-11-29 · Branch: `feat/mtld3d-backend` · Status: **Etapas 1, 2 e 3 (bring-up Fallout 3) concluídas e verificadas**

## 1. Resumo da decisão arquitetural

Em vez de rebasear o fork obsoleto `kanapitsas/mtld3d` (`feat/native-host`, 46 commits atrás) ou portar `com32`/`d3d9_bridge.cpp` em C++ do Recomp-Framework (como sugerido inicialmente na [análise comparativa](COMPARATIVE-RECOMP-ANALYSIS-2026-11-29.md)), adotamos um caminho mais direto e de menor manutenção:

- **Base `mtld3d`:** PR #1276 (`athei/mtld3d`, branch `feat/native-d3d`, commit `da3caadedf820f0286e3480a8bf37952f41b3e38`), que já compila `libd3d9.dylib` nativo arm64 exportando `_Direct3DCreate9` e `_Direct3DCreate9Ex` e aceitando um `NSView*` diretamente em `hDeviceWindow`/`hFocusWindow`.
- **Delta mínimo no `mtld3d`:** apenas 2 patches exportados em `patches/mtld3d/`.
- **Ponte 32↔64-bit pura em C:** `upstream/recomp/host/d3d9_mtld3d.c` sobre o nosso `com.h`/`gheap.c`/`shims.h` existente, ativada por opt-in via `FNV_RENDERER=mtld3d` (o backend `legacy` continua sendo o padrão).
- **Zero acoplamento com áudio (`SwARc`) e sem present hook ainda:** LSFG, SMAA/FXAA e gravação ficam no `legacy` até a Etapa 4.

---

## 2. O que foi implementado

### 2.1 Patches no `mtld3d` (branch local `feat/native-d3d-port` em `/Users/pedro/git/mtld3d`)
Exportados em `patches/mtld3d/`:
- `patches/mtld3d/0001-config-add-shaderCache.dir-to-relocate-disk-shader-c.patch`: adiciona a chave `shaderCache.dir` ao `MTLD3D_CONFIG` (`windows/core/src/config.rs`, `windows/core/src/encoder_config.rs`, `windows/d3d9/src/encoder.rs`) para manter o cache de shaders fora do `.app`.
- `patches/mtld3d/0002-metal-guard-setMathMode-for-macOS-14-Sonoma-compatib.patch`: protege `MTLCompileOptions::setMathMode:` com `respondsToSelector:` nos 6 call sites de produção (`unix/unix/src/metal/shader.rs` e shaders auxiliares) para compatibilidade com macOS 14 Sonoma.
- `patches/mtld3d/README.md`: instruções exatas de build (`make WINE_SDK=/tmp native-d3d` e `make WINE_SDK=/tmp test-native-d3d`).

### 2.2 Exposição do `NSView*` hospedeiro
- `macos/FNVSurface.h`: declara `void *fnv_host_view(void);`.
- `macos/FNVApp.m`: guarda `hostMetalView = self.metalView;` e implementa `fnv_host_view(void)` (com fallback offscreen em `NSWindow`+`NSView` ocultos na main thread para execuções headless). Isso preserva nossa janela borderless e compatibilidade com notch.

### 2.3 Ponte COM 32-bit guest ↔ 64-bit nativo `mtld3d`
- `upstream/recomp/host/d3d9_mtld3d.h` e `upstream/recomp/host/d3d9_mtld3d.c`:
  - `dlopen` preguiçoso: `FNV_MTLD3D_DYLIB` → `@executable_path/../Frameworks/libmtld3d.dylib` → `@rpath/libmtld3d.dylib`.
  - Configuração automática de `MTLD3D_CONFIG`:
    - `adapter.spoof=amd` para Skyrim (`FNV_GAME_SKYRIM`), `nvidia` para FO3/FNV/Oblivion;
    - `shaderCache.dir` (via `FNV_MTLD3D_CACHE_DIR` ou `~/Library/Caches/...`);
    - `log.dir` (via `FNV_MTLD3D_LOG_DIR` ou `~/Library/Logs/...`);
    - `color.hdr.enable=false`, limites de memória (`vbibRetentionCapMb`, `vramBudgetCapMb`, `pageboxPoolCapMb`), `present.maxFps` e `debug.presentOccluded`.
  - Tabela de proxies COM (`Wrap`) + tabela de GUIDs + despachante genérico orientado a assinaturas (400 thunks estáticos).
  - Handlers manuais para diferenças de ABI/layout 32↔64-bit:
    - `IUnknown` (`QueryInterface`, `AddRef`, `Release`);
    - `GetAdapterIdentifier` (1104B host → 1100B guest);
    - `CreateDevice`/`Ex`, `Reset`/`Ex`, `CreateAdditionalSwapChain`, `GetPresentParameters` (`D3DPRESENT_PARAMETERS` 56B↔64B, forçando `Windowed=1`, `FullScreen_RefreshRateInHz=0`, `hDeviceWindow=fnv_host_view()` e default `SwapEffect=1` para callers sintéticos como `FNVProbe`);
    - `GetCreationParameters` (24B host → 16B guest);
    - `Clear`, `SetNPatchMode`, `GetNPatchMode` (ABI `float` ARM64);
    - `Present`/`Ex`/`SwapChain::Present` (com hooks `input_script_tick` e `fnv_wait_active`);
    - `Lock`/`Unlock`, `LockRect`/`UnlockRect`, `LockBox`/`UnlockBox` com staging transiente em memória guest;
    - Delegação dos 5 helpers usados por `d3dx9.c` (`d3d9_mtld3d_create_texture`, `d3d9_mtld3d_texture_level_data`, `d3d9_mtld3d_texture_dirty`, `d3d9_mtld3d_surface_load`, `d3d9_mtld3d_load_surface_from_surface`).

### 2.4 Integração em `d3d9.c` e `tools/build.py`
- `upstream/recomp/host/d3d9.c`:
  - Stubs `__attribute__((weak))` para `d3d9_mtld3d_*` (permite que testes C standalone que compilam apenas `d3d9.c` continuem linkando sem alterações).
  - Despacho em `Direct3DCreate9_` e adição de `Direct3DCreate9Ex_` (mantendo `"Direct3DCreate9"` no índice 0 de `d3d9_shims`, como esperado por `FNVProbe.c`).
  - Delegação dos 5 helpers do `d3dx9.c` e retorno antecipado em `d3d9_texture_check` quando `d3d9_mtld3d_active()` é verdadeiro.
- `tools/build.py`:
  - Adicionado `d3d9_mtld3d` aos fontes do target `probe`.
  - Nova flag `--mtld3d-dylib <path>`: copia para `Contents/Frameworks/libmtld3d.dylib`, aplica `chmod 0o755`, `install_name_tool -id @rpath/libmtld3d.dylib`, `-Wl,-rpath,@executable_path/../Frameworks` e `codesign --force --sign -`.

### 2.5 Teste end-to-end da ponte
- `tests/mtld3d_bridge_test.m` e `tests/mtld3d_bridge_test.py`: exercita `Direct3DCreate9`, `GetAdapterIdentifier`, `GetDeviceCaps`, `CreateDevice` (com `Windowed=FALSE` reescrito para `TRUE`), `CreateTexture` + `LockRect` + `UnlockRect`, `CreateVertexBuffer` + `Lock` + `Unlock`, `Clear`, `Present` e `Release`.

---

## 3. Verificações executadas

| Verificação | Resultado |
|---|---|
| `make -C /Users/pedro/git/mtld3d WINE_SDK=/tmp native-d3d && test-native-d3d` | **PASS** (53/53 testes, 0 falhas; `_Direct3DCreate9` e `_Direct3DCreate9Ex` exportados) |
| `python3 tools/build.py host-check --game {fnv,fallout3,skyrim,oblivion}` | **PASS** nos 4 jogos |
| `python3 tests/mtld3d_bridge_test.py` | **PASS** (todos os passos COM 32↔64-bit) |
| `bash tests/run.sh` | **PASS** |
| `python3 tests/occlusion_query_test.py` | **PASS** |
| `python3 tests/d3d9_graphics_fixes_test.py` | **PASS** |
| `python3 tests/texture_lifetime_test.py` | **PASS** |
| `python3 tests/texture_copy_test.py` | **PASS** |
| `FNVProbe.app` (`--mtld3d-dylib`, `codesign --verify --deep --strict`) em `FNV_RENDERER=legacy` e `FNV_RENDERER=mtld3d` | **PASS** (carregou `@executable_path/../Frameworks/libmtld3d.dylib`, renderizou 960×540, logs/cache fora do `.app`) |

> **Nota sobre testes pré-existentes na `main`:** `tests/movie_draw_test.py` (`_fnv_lsfg_mode`) e `tests/texture_residency_test.py` (`_host_path`) falham no link por stubs ausentes que já existiam na `main`, sem relação com estas alterações.

---

## 4. Etapa 3 — Bring-up em jogo real (Fallout 3)

### 4.1 Endurecimento pré-voo em `upstream/recomp/host/d3d9_mtld3d.c`
- `configure_mtld3d_env()`: agora respeita `FNV_MTLD3D_CACHE_DIR` e `FNV_MTLD3D_LOG_DIR` quando definidos e cria automaticamente os diretórios (`ensure_dir_p`).
- `IDirect3D9::GetAdapterMonitor` (slot 15): retorna `0x00070001u` (compatível com o legado `d3d9.c`).
- `IDirect3D9::GetAdapterIdentifier` (slot 5): sobrescreve `Description` (offset `512`) com `fnv_display_adapter_description()`, mantendo paridade com o `sD3DDevice` gravado pelo launcher macOS (`FNVDisplay.c`/`OptionsFallout.m`/`OptionsSkyrim.m`). Sem isso, o check de startup do Fallout 3 (`g_6b9ad0`) detecta mismatch de GPU, destrói a pool de 6 threads do `BSWin32TaskletManager` e tenta lançar `FalloutLauncher.exe`, causando hang infinito em `NavMeshObstacleManager` (`g_6653b0`) ao carregar saves ou iniciar New Game. Coberto por asserção de regressão em `tests/mtld3d_bridge_test.m`.
- `d3d9_mtld3d_load_surface_from_surface()`: adicionado fallback de cópia CPU via `LockRect` para superfícies lockáveis de mesmo formato quando `StretchRect` falha (ex.: `D3DPOOL_MANAGED` / `D3DPOOL_SYSTEMMEM`).
- `after_present_hooks()`: log leve de progresso de frames (`frame=1`, `60` e a cada `300`).

### 4.2 Build e verificação em Fallout 3 (`build/f3-mtld3d/Fallout 3.app`)
- Build completo (`tools/build.py game --game fallout3 ... --mtld3d-dylib ... --no-call-trace --out build/f3-mtld3d`): **PASS** (396 objetos, `Contents/Frameworks/libmtld3d.dylib` assinado e verificado via `codesign --verify --deep --strict`).
- **Gameplay interativo `FNV_RENDERER=mtld3d`:** **PASS** — menu principal, carregamento de save (**Continue**), renderização sem glitches visuais e bom FPS. (SMAA 1x e LSFG 3.1 seguem exclusivos do `legacy` até a Etapa 4.)
- **Sanity check `FNV_RENDERER=legacy` (8s):** `LEGACY_BOOT_OK_8S` (69 frames, sem regressões).

### 4.3 Comandos para teste interativo (A/B visual e gameplay)
```bash
# Modo mtld3d
FNV_ROOT="/Users/pedro/Applications/Fallout 3.app/Contents/Resources/GameData" \
FNV_RENDERER=mtld3d \
"build/f3-mtld3d/Fallout 3.app/Contents/MacOS/Fallout3"

# Modo legacy (mesmo .app)
FNV_ROOT="/Users/pedro/Applications/Fallout 3.app/Contents/Resources/GameData" \
FNV_RENDERER=legacy \
"build/f3-mtld3d/Fallout 3.app/Contents/MacOS/Fallout3"
```

---

## 5. Próximos passos

1. Validar gameplay interativo no Fallout 3 (load de save, shaders, água/sombras, queries, resize/fullscreen, performance de `Lock`/`LockRect` staging) e commitar as melhorias em `d3d9_mtld3d.c`.
2. Repetir a validação A/B nos demais jogos (FNV, Oblivion — verificando o hang após load documentado no `mtld3d` — e Skyrim).
3. Decidir por jogo quais promovem `mtld3d` e se há demanda para a **Etapa 4** (present hook para LSFG/SMAA/FXAA/gravação).
