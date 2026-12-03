# Handoff: Apple Frame Gen (2x/4x), Metal HUD (F12) e FidelityFX CAS

Data: 2026-12-01 · Repositório: `/Users/pedro/git/MacBeth` (anteriormente `Fallout-ElderScrolls-macOS-Port`) · Branch: `main` · HEAD: `c6ea54a`

Status:
- **Apple Frame Gen (2x/4x) + atalhos Metal HUD (`F7`/`F9`/`F12`):** concluídos e commitados em `70cc7ca` (já no `origin/main`).
- **FidelityFX CAS (Contrast Adaptive Sharpening) + seletor nos launchers:** implementado nos 2 backends e nos 3 launchers, compilado e instalado em `/Users/pedro/Applications/Fallout 3.app`, **aguardando teste visual do usuário antes do commit**.

## 1. Resumo do que foi feito na sessão

### 1.1 Commit `70cc7ca` — Apple Frame Gen (2x/4x) e Metal HUD
- Corrigidos travamento ao carregar saves e lag de cursor associados ao Apple Frame Gen.
- Adicionada opção **Apple Frame Gen 4x (Free)** nos launchers (além do **2x**). Em testes reais no Fallout 3, ambos rodam sem quebrar; o efeito "líquido" ao girar a câmera em 4x é esperado quando a taxa de quadros base real é baixa.
- Corrigido o suporte aos atalhos do **Metal Performance HUD** (`F7`, `F9` e `F12`). O `F12` passou a abrir a janela flutuante de configuração do HUD (nota pendente: o cursor do macOS reaparece, mas ainda sem controle livre para fechar a janela diretamente com o mouse).

### 1.2 Working tree atual (não commitado) — FidelityFX CAS
Adaptado do shader `PostProcess.metal` do `/Users/pedro/git/MetalGoose`, com seletor dedicado nos launchers de todos os jogos:

- **Níveis de nitidez** (mapeando `Light=0.8`, `Balanced=1.0`, `Strong=1.2` do MetalGoose via `(s - 0.4) / 0.8`):
  - `0` — **Off** (`0.00`, passe ignorado)
  - `1` — **Light** (`0.50`)
  - `2` — **Balanced** (`0.75`)
  - `3` — **Strong** (`1.00`)
  - Fórmula no fragment shader `cas_fs`: `half peak = -1.0h / mix(8.0h, 5.0h, sharpness);`
- **Ordem no pipeline** (ambos os backends, `mtld3d` e Metal legado):
  - Pós-AA (`SMAA`/`FXAA`) → Upscaler (`MetalFX Spatial` / `Bilinear`) → **FidelityFX CAS** → Gravação / Frame Generation (`LSFG 3.1` / `Apple Frame Gen`).
  - Funciona tanto com `Render Scale < 100%` quanto em resolução nativa (`100%`).
- **Overrides por ambiente:** `FNV_SHARPNESS` (Fallout 3 / FNV / Oblivion) e `SKYRIM_SHARPNESS` (Skyrim), aceitando `off`/`none`/`0`, `light`/`low`/`1`, `balanced`/`medium`/`on`/`2`, `strong`/`high`/`3`.

## 2. Arquivos modificados (pendentes de commit)

| Arquivo | Alteração |
|---|---|
| `macos/FNVDisplay.h` | Declara `fnv_graphics_set_sharpness(int)` e `fnv_graphics_sharpness(void)`. |
| `macos/FNVDisplay.c` | Armazena `graphics_sharpness` (`0..3`) com fallback/override de `FNV_SHARPNESS` / `SKYRIM_SHARPNESS`. |
| `macos/FNVOptions.h` | Adiciona `int sharpness;` ao final de `FNVLaunchSettings`. |
| `macos/FNVApp.m` | Chama `fnv_graphics_set_sharpness(0)` em probe mode e `fnv_graphics_set_sharpness(settings.sharpness)` em `launchWithSettings:`. |
| `macos/FNVPostProcess.m` | Adiciona `pp_cas_ensure`, `pp_run_cas` (shader FidelityFX CAS), limpeza em `pp_reset_device`, atualização do fast-path e log `CAS=%s` para o backend `mtld3d`. |
| `upstream/recomp/host/d3d9_metal.m` | Adiciona `cas_ensure_pipelines`, `run_cas` e chamada em `d3d_backend_present_impl` logo após MetalFX Spatial / bilinear (backend Metal legado). |
| `macos/OptionsFallout.m` | Seletor `Sharpness (CAS):` abaixo de `Upscaler:`, persistência em `NSUserDefaults` (`Sharpness`), env `FNV_SHARPNESS` e ajuste de altura da janela (`casH = 31`). |
| `macos/OptionsOblivion.m` | Mesmo seletor `Sharpness (CAS):`, persistência, env `FNV_SHARPNESS` e ajuste de layout (`casH = 31`). |
| `macos/OptionsSkyrim.m` | Mesmo seletor `Sharpness (CAS):`, persistência (`SkyrimSharpness`), env `SKYRIM_SHARPNESS` e ajuste de layout (`casH = 31`). |

> Nota: `git status` também mostra `.agents/` como diretório não rastreado — não incluir no commit do CAS.

## 3. Verificações já executadas

| Verificação | Resultado |
|---|---|
| `python3 tools/build.py host-check` | **PASS** (39 fontes compilados para arm64 macOS, 0 erros / 0 avisos) |
| Rebuild `build/f3-mtld3d/Fallout 3.app` (com `libmtld3d.dylib` e ícone preservado) | **PASS** (398 objetos reutilizados) |
| Deploy em `/Users/pedro/Applications/Fallout 3.app/Contents/MacOS/Fallout3` | **PASS** (string `Sharpness (CAS):` confirmada no binário) |
| `codesign --verify --deep --strict` em ambos os `.app` | **PASS** |

### Notas operacionais de build no ambiente
- **`iconutil -c icns` no sandbox:** falha com `Invalid Iconset.` ao rodar dentro do shell restrito; ao recompilar via script local, preservar o `AppIcon.icns` já existente do `.app` (ou compilar fora do sandbox).
- **Diretório renomeado:** durante a sessão o repositório foi renomeado de `/Users/pedro/git/Fallout-ElderScrolls-macOS-Port` para `/Users/pedro/git/MacBeth`. Qualquer comando de build/rebuild deve usar `/Users/pedro/git/MacBeth` como `cwd` e `--out`.
- **Compilação em background que escapou:** no final do build anterior, um processo Python/Clang lançado em background ficou rodando além do timeout do cliente. Antes de iniciar novos builds, conferir no Monitor de Atividade ou no terminal se restou algum processo `rebuild_f3.py` / `tools/build.py` e remover arquivos temporários em `/tmp/rebuild_f3*`.

## 4. Próximos passos

1. **Testar o FidelityFX CAS no Fallout 3:** abrir `/Users/pedro/Applications/Fallout 3.app` (segurar **Option ⌥** se o launcher estiver sendo pulado) e comparar **Off / Light / Balanced / Strong**, tanto em `100%` nativo quanto com `Render Scale < 100%` + `MetalFX Spatial`.
2. **Commitar o CAS:** se o resultado visual estiver bom, fazer commit apenas dos 9 arquivos listados na seção 2 (ex.: `postprocess: add FidelityFX CAS sharpness pass and launcher selector`) e dar push.
3. **Opcional (follow-up):**
   - Investigar o controle do cursor quando a janela de configuração do Metal HUD (`F12`) é aberta (para permitir interagir/fechar com o mouse sem precisar sair do jogo).
   - Recompilar FNV, Skyrim e Oblivion com o CAS quando for testá-los.
# Handoff: Apple Frame Gen (2x/4x), Metal HUD (F12) e FidelityFX CAS

Data: 2026-12-01 · Repositório: `/Users/pedro/git/MacBeth` (anteriormente `Fallout-ElderScrolls-macOS-Port`) · Branch: `main` · HEAD: `c6ea54a`

Status:
- **Apple Frame Gen (2x/4x) + atalhos Metal HUD (`F7`/`F9`/`F12`):** concluídos e commitados em `70cc7ca` (já no `origin/main`).
- **FidelityFX CAS (Contrast Adaptive Sharpening) + seletor nos launchers:** implementado nos 2 backends e nos 3 launchers, compilado e instalado em `/Users/pedro/Applications/Fallout 3.app`, **aguardando teste visual do usuário antes do commit**.

## 1. Resumo do que foi feito na sessão

### 1.1 Commit `70cc7ca` — Apple Frame Gen (2x/4x) e Metal HUD
- Corrigidos travamento ao carregar saves e lag de cursor associados ao Apple Frame Gen.
- Adicionada opção **Apple Frame Gen 4x (Free)** nos launchers (além do **2x**). Em testes reais no Fallout 3, ambos rodam sem quebrar; o efeito "líquido" ao girar a câmera em 4x é esperado quando a taxa de quadros base real é baixa.
- Corrigido o suporte aos atalhos do **Metal Performance HUD** (`F7`, `F9` e `F12`). O `F12` passou a abrir a janela flutuante de configuração do HUD (nota pendente: o cursor do macOS reaparece, mas ainda sem controle livre para fechar a janela diretamente com o mouse).

### 1.2 Working tree atual (não commitado) — FidelityFX CAS
Adaptado do shader `PostProcess.metal` do `/Users/pedro/git/MetalGoose`, com seletor dedicado nos launchers de todos os jogos:

- **Níveis de nitidez** (mapeando `Light=0.8`, `Balanced=1.0`, `Strong=1.2` do MetalGoose via `(s - 0.4) / 0.8`):
  - `0` — **Off** (`0.00`, passe ignorado)
  - `1` — **Light** (`0.50`)
  - `2` — **Balanced** (`0.75`)
  - `3` — **Strong** (`1.00`)
  - Fórmula no fragment shader `cas_fs`: `half peak = -1.0h / mix(8.0h, 5.0h, sharpness);`
- **Ordem no pipeline** (ambos os backends, `mtld3d` e Metal legado):
  - Pós-AA (`SMAA`/`FXAA`) → Upscaler (`MetalFX Spatial` / `Bilinear`) → **FidelityFX CAS** → Gravação / Frame Generation (`LSFG 3.1` / `Apple Frame Gen`).
  - Funciona tanto com `Render Scale < 100%` quanto em resolução nativa (`100%`).
- **Overrides por ambiente:** `FNV_SHARPNESS` (Fallout 3 / FNV / Oblivion) e `SKYRIM_SHARPNESS` (Skyrim), aceitando `off`/`none`/`0`, `light`/`low`/`1`, `balanced`/`medium`/`on`/`2`, `strong`/`high`/`3`.

## 2. Arquivos modificados (pendentes de commit)

| Arquivo | Alteração |
|---|---|
| `macos/FNVDisplay.h` | Declara `fnv_graphics_set_sharpness(int)` e `fnv_graphics_sharpness(void)`. |
| `macos/FNVDisplay.c` | Armazena `graphics_sharpness` (`0..3`) com fallback/override de `FNV_SHARPNESS` / `SKYRIM_SHARPNESS`. |
| `macos/FNVOptions.h` | Adiciona `int sharpness;` ao final de `FNVLaunchSettings`. |
| `macos/FNVApp.m` | Chama `fnv_graphics_set_sharpness(0)` em probe mode e `fnv_graphics_set_sharpness(settings.sharpness)` em `launchWithSettings:`. |
| `macos/FNVPostProcess.m` | Adiciona `pp_cas_ensure`, `pp_run_cas` (shader FidelityFX CAS), limpeza em `pp_reset_device`, atualização do fast-path e log `CAS=%s` para o backend `mtld3d`. |
| `upstream/recomp/host/d3d9_metal.m` | Adiciona `cas_ensure_pipelines`, `run_cas` e chamada em `d3d_backend_present_impl` logo após MetalFX Spatial / bilinear (backend Metal legado). |
| `macos/OptionsFallout.m` | Seletor `Sharpness (CAS):` abaixo de `Upscaler:`, persistência em `NSUserDefaults` (`Sharpness`), env `FNV_SHARPNESS` e ajuste de altura da janela (`casH = 31`). |
| `macos/OptionsOblivion.m` | Mesmo seletor `Sharpness (CAS):`, persistência, env `FNV_SHARPNESS` e ajuste de layout (`casH = 31`). |
| `macos/OptionsSkyrim.m` | Mesmo seletor `Sharpness (CAS):`, persistência (`SkyrimSharpness`), env `SKYRIM_SHARPNESS` e ajuste de layout (`casH = 31`). |

> Nota: `git status` também mostra `.agents/` como diretório não rastreado — não incluir no commit do CAS.

## 3. Verificações já executadas

| Verificação | Resultado |
|---|---|
| `python3 tools/build.py host-check` | **PASS** (39 fontes compilados para arm64 macOS, 0 erros / 0 avisos) |
| Rebuild `build/f3-mtld3d/Fallout 3.app` (com `libmtld3d.dylib` e ícone preservado) | **PASS** (398 objetos reutilizados) |
| Deploy em `/Users/pedro/Applications/Fallout 3.app/Contents/MacOS/Fallout3` | **PASS** (string `Sharpness (CAS):` confirmada no binário) |
| `codesign --verify --deep --strict` em ambos os `.app` | **PASS** |

### Notas operacionais de build no ambiente
- **`iconutil -c icns` no sandbox:** falha com `Invalid Iconset.` ao rodar dentro do shell restrito; ao recompilar via script local, preservar o `AppIcon.icns` já existente do `.app` (ou compilar fora do sandbox).
- **Diretório renomeado:** durante a sessão o repositório foi renomeado de `/Users/pedro/git/Fallout-ElderScrolls-macOS-Port` para `/Users/pedro/git/MacBeth`. Qualquer comando de build/rebuild deve usar `/Users/pedro/git/MacBeth` como `cwd` e `--out`.
- **Compilação em background que escapou:** no final do build anterior, um processo Python/Clang lançado em background ficou rodando além do timeout do cliente. Antes de iniciar novos builds, conferir no Monitor de Atividade ou no terminal se restou algum processo `rebuild_f3.py` / `tools/build.py` e remover arquivos temporários em `/tmp/rebuild_f3*`.

## 4. Próximos passos

1. **Testar o FidelityFX CAS no Fallout 3:** abrir `/Users/pedro/Applications/Fallout 3.app` (segurar **Option ⌥** se o launcher estiver sendo pulado) e comparar **Off / Light / Balanced / Strong**, tanto em `100%` nativo quanto com `Render Scale < 100%` + `MetalFX Spatial`.
2. **Commitar o CAS:** se o resultado visual estiver bom, fazer commit apenas dos 9 arquivos listados na seção 2 (ex.: `postprocess: add FidelityFX CAS sharpness pass and launcher selector`) e dar push.
3. **Opcional (follow-up):**
   - Investigar o controle do cursor quando a janela de configuração do Metal HUD (`F12`) é aberta (para permitir interagir/fechar com o mouse sem precisar sair do jogo).
   - Recompilar FNV, Skyrim e Oblivion com o CAS quando for testá-los.
