# Análise comparativa: pipelines de recompilação estática e arquitetura de shims

Data: 2026-11-29 · atualizado em 2026-12-04 (§15) · Escopo: 9 repositórios em `~/git` + `mtld3d` · Autor: análise técnica (agente)

Este documento compara o nosso port (`MacBeth`, antigo `Fallout-ElderScrolls-macOS-Port`) com os projetos
`source-recomp`, `DOOM-Recomp`, `RE1-Remake-Recomp`, `macIV`, `macMirror`,
`Wolfenstein-TNO-Recomp`, `macVC`, `darksouls-mac`, o recompilador `SwARc` e o backend
gráfico `mtld3d`.

> **`portal2-recomp` foi excluído.** Ele é o **mesmo commit e a mesma árvore** do
> `source-recomp` (`44192e1`, tree `bcb5c4d`); só existem `config/local.json` e `deps/`
> não versionados. Não é uma versão antiga nem um fork divergente — é o mesmo snapshot.

> **`x86recomp` foi excluído.** O checkout local é um **snapshot ancestral do `SwARc`**
> (25/10; `git merge-base --is-ancestor` = sim, **0 commits próprios**). O que existe de
> extra está nos **forks** usados por outros ports — `aplaino/x86recomp` branch
> `darksouls` (Metal/SEH) e o kit do `macIV` — e é analisado dentro de `darksouls-mac` e
> `macIV`, não como projeto separado.

Ele responde diretamente a três perguntas:

1. De onde vêm a pipeline de recompilação e os shims que herdamos?
2. Quão avançado cada projeto é em cada aspecto, e o que custaria trazer o que é melhor?
3. O `source-recomp` já usa `mtld3d` hoje? E o que isso significa para nós?
4. O que o `RE1-Remake-Recomp` muda no quadro — e como migrar para o `mtld3d`?

> **Nota de método.** Tudo que é afirmação sobre código foi lido no checkout local
> (com `file:line` quando relevante). Quando dependi de README/issue/PR externos, está
> marcado. Números de LOC são linhas físicas (`wc -l`). Notas de maturidade são 1–5 e
> comparam **capacidade entregue**, não esforço.

---

## 1. Sumário executivo

- **A nossa pipeline não é um fork de nenhum recompilador conhecido.** Ela nasceu no
  `thetheoryofR/Fallout-NV-MacOS` (MIT, out/2026): Ghidra analisa, `DumpPcode.java`
  exporta P-code, `emit.py` traduz P-code → C. O `FNV-iOS-Shim` (arjuk95) importou isso
  e o nosso repositório é a continuação desktop. Os shims (D3D9→Metal, Win32, áudio)
  também são originais, não vêm do Wine/DXVK/SwARc.
- **Nenhum emissor é um upgrade “drop-in” do `emit.py`.** O `emit.py` está no pelotão da
  frente em *ship-ability* (fallback Unicorn, 4 jogos, integração com os shims) e na
  frente em custo de manutenção (843 linhas). Os outros ganham em pontos específicos:
  x87 exato e SEH (`SwARc`), verificação fail-closed e auditoria de cobertura
  (`source-recomp`), flags lazy com fixpoint entre chamadas (`macMirror`/`RunnerRecompiled`),
  hooks em tempo de lift (`macIV`).
- **`RE1-Remake-Recomp` é o análogo mais próximo do nosso**: 32-bit Windows, D3D9
  (MT Framework), usando o alvo `win32` do Recomp-Framework — que foi escrito para ele.
  Em vez de emular D3D9, ele **reescreve 99 call sites** para nativo e **substitui o
  replay de draw packets** do engine por um renderizador Metal direto, com os 3.152
  shaders SM3 convertidos em build time (`sm3msl`: dxbc-spirv → SPIR-V → SPIRV-Cross).
  Tem shadow mode para A/B contra o DXVK. É a prova de que 32-bit D3D9 → Metal é viável
  fora do mtld3d; o preço é ser específico do engine e falhar duro em call site não
  coberto.
- **`mtld3d` é, de longe, a implementação D3D9 mais madura do conjunto** (≈361 mil linhas
  Rust, 4.496 testes, 26 jogos testados, perfis prontos para Fallout 3, FNV e Oblivion).
  Mas ele é **Wine-first**: o build nativo para hosts recompilados ainda não está no
  upstream, e o problema de memória de `Lock` para guests de 32 bits continua aberto
  (`athei/mtld3d#1248`).
- **O `source-recomp` já usa `mtld3d` hoje, como renderer padrão**, através de um fork
  pinado (`kanapitsas/mtld3d`, branch `feat/native-host`, commit `101f37d`) que adiciona
  um crate nativo e o contrato `d3d9metal.h` (com `alloc_app`, `metal_layer`,
  `blocking_begin/end`). Esse pin está **46 commits atrás do main atual**; o head da PR
  #1276 é o `feat/native-d3d`, **4 à frente e 0 atrás** do main. A PR “Build d3d9 as a
  native macOS library” é a
  [`athei/mtld3d#1276`](https://github.com/athei/mtld3d/pull/1276), **aberta** (25–27/11,
  56 arquivos, +5.179/−2.604, `mergeable_state: clean`), e é o caminho “upstream-first”,
  ainda sem resolver a memória de `Lock`.
- **Para nós, trocar o backend agora é uma aposta de risco médio-alto com ganho provável.**
  Ganharíamos correção D3D9/formato/shader e D3D9Ex; perderíamos as features que vivem no
  nosso `present` (LSFG frame generation, MetalFX, SMAA/FXAA, gravação, limite de FPS) e
  herdaríamos um risco concreto: o próprio `mtld3d` lista Oblivion como “trava depois de
  carregar um save” nos testes dele. O caminho defensável é **backend opcional atrás de
  flag (`FNV_RENDERER=mtld3d`), com A/B por jogo**, não substituição.
  *(Atualização 29/11/2026 — ver nota de revisão na §12.8 e [HANDOFF-MTLD3D-BACKEND-2026-11-29.md](HANDOFF-MTLD3D-BACKEND-2026-11-29.md): na prática, não foi necessário rebasear `feat/native-host` nem portar `com32`/`d3d9_bridge.cpp` em C++; a PR #1276 `feat/native-d3d` + 2 patches mínimos + ponte pura em C `d3d9_mtld3d.c` sobre o nosso `com.h` já entregaram as Etapas 1 e 2 funcionando e testadas.)*
- **Atualização 2026-12-01 — a migração está concluída e a recomendação acima (“backend opcional atrás de flag, não substituição”) foi superada pela implementação:** o `mtld3d` é hoje o **backend padrão dos quatro jogos**, o nosso renderer virou o fallback **`legacy`**, e o present hook preservou LSFG/frame generation, MetalFX, SMAA/FXAA, CAS e gravação. A estimativa de 12–20 semanas (§12.3) não se confirmou: foram ~2 dias de implementação. O relatório completo está na **§14**.
- **O filtro do intercom do Fallout 3 é acionado por dados do jogo** (flag “Modulates
  Voice” + `fFilterDistortionGain`/`fFilterPEQGain`/`fFilterdBAttenuation` no
  `FALLOUT.INI`). Há duas implementações possíveis: o engine anexa **DSFX ParamEq +
  Distortion** ao buffer, ou faz o DSP internamente. Os nomes/defaults batem com
  DirectSoundFX (o default de `fGain` do Distortion é -18 dB; o “stock” relatado é
  -18.5), e o nosso `SetFX` falha de propósito — então o trace decide. **Não se deve
  hardcodar um filtro de rádio no host**; se for DSFX, implementa-se o efeito
  parametrizado. Independentemente disso, o nosso shim descarta áudio 3D inteiro
  (`SetPosition`/`SetMinDistance` “accepted and dropped”), o que por si só explica
  “parece um NPC colado no ouvido”.
- **Existe implementação melhor de áudio, e ela é licenciável:** o `SwARc` (MIT; o
  `x86recomp` é seu snapshot ancestral) tem DirectSound3D real
  (pan/atenuação/commit deferido), EAX 1–3 no provider Miles e reverb FDN com IRs
  medidos de uma Audigy 2 ZS (`src/runtime/audio/`, ≈3.6 mil linhas). Não tem DSFX/EAX no provider DirectSound — mas é muito melhor que o nosso
  mixer de volume/pan e é o doador certo para 3D/ambiente.

---

## 2. Como ler as notas

| Nota | Significado |
|---|---|
| 5 | Estado da arte no aspecto; referência para os outros |
| 4 | Maduro e testado, com lacunas conhecidas |
| 3 | Funciona no caminho principal, mas frágil/incompleto |
| 2 | Cobre o básico, com stubs ou riscos claros |
| 1 | Ausente, experimental ou não confiável |

Esforço: **S** ≤ 1 semana · **M** 1–4 semanas · **L** 1–3 meses · **XL** > 3 meses
(uma pessoa, já familiarizada com o código).

---

## 3. Baseline: o nosso port e a proveniência

### 3.1 Pipeline

```
PE (Fallout3.exe / FalloutNV.exe / TESV.exe / Oblivion.exe)
  │
  ├─ Ghidra headless + passes Java:
  │    FixNoReturn, ResolveJumpTables, ResolveCrtOperationTables,
  │    FixEntries, RepairCallContinuations, ExportSymbols, DumpPcode
  │    → P-code JSONL (+ extra_entries, jumptables, noreturn)
  │
  ├─ tools/translate/emit.py (843 linhas)
  │    P-code → C, uma função C por função guest, label por instrução,
  │    branches = goto, calls diretas = chamadas C, indiretas = rt_call
  │    + flaglive.py: liveness de flags entre chamadas
  │    → tu_XXXXX.c (TU por faixa de 32 KiB de código guest), table.c, stubs.c
  │
  ├─ clang -target arm64 -O1 (tools/build.py, cache de objetos por hash)
  │
  └─ runtime: upstream/recomp/rt.h + host shims (C/ObjC)
       guest de 4 GiB mapeado em 0x300000000000
       Unicorn fallback (upstream/recomp/host/fallback.c) para função não emitida
```

Números do nosso checkout:

| Item | Valor |
|---|---|
| Funções mapeadas (FNV / FO3 / Skyrim / Oblivion) | 86.069 / 83.029 / 78.498 / 44.597 |
| Entradas extras (secundárias/recuperadas) | 6.868 / 1.763 / 6 / 6.385 |
| `emit.py` | 843 linhas |
| `flaglive.py` | 150 linhas |
| Host shims (`upstream/recomp/host/*.c/.m`) | 13.464 linhas |
| D3D9 (`d3d9.c` + `d3d9_metal.m` + `sm2msl.c`) | 4.206 linhas |
| Áudio (`dsound.c` + `xaudio2.c` + mixers macOS) | 1.776 linhas |
| Testes | 53 arquivos, 10 workflows de CI, difftest contra Unicorn (426 linhas) |
| Modelo de valores | `unsigned __int128` por varnode (M0, correção primeiro) |
| x87 | `double`, com TOP reconstruído por mnemônico e `f80_get/f80_put` na memória |

### 3.2 De onde veio (e o que é nosso)

- `upstream/LICENSE`: **MIT, “Copyright (c) 2026 thetheoryofR”**. O README do
  `thetheoryofR/Fallout-NV-MacOS` descreve exatamente a pipeline acima (Ghidra →
  P-code → `emit.py` → C, 93.500 funções no FNV, Unicorn só como rede de segurança).
  O `docs/DESIGN.md` de lá assume que é um lifter P-code próprio, não um fork.
- O nosso primeiro commit (`7f17241`, 03/11/2026, arjunkl) importa o shim de iPhone;
  o remote `upstream` é `arjuk95-dot/FNV-iOS-Shim`, que por sua vez declara herdar do
  `Fallout-NV-MacOS`.
- **Adições nossas** (não estão no upstream original): `flaglive.py` (liveness
  whole-program de flags), classificação FXAM, TOP explícito no register file, suporte
  unificado a Skyrim LE / Fallout 3 / Oblivion, D3D9 com `sm2msl`, features de present
  (LSFG, MetalFX, SMAA/FXAA), mixers nativos, script extender, installer multi-jogo.
- **Conclusão:** a arquitetura é original e independente; não há linhagem
  N64Recomp/SwARc/Dolphin/DXVK no emissor. Isso é bom para licença (MIT → GPLv3 é
  compatível) e ruim no sentido de que não herdamos os testes/oráculos de ninguém.

---

## 4. Mapa geral dos projetos

| Projeto | Jogo(s) / guest | Emissor | Gráficos | Áudio | Licença | Estado |
|---|---|---|---|---|---|---|
| **Nosso** | FO3/FNV/Skyrim LE/Oblivion, x86-32 Windows | Ghidra P-code → C | D3D9→Metal próprio (≈4,2k linhas) | DSound/XAudio2→AVAudioEngine, PCM | GPLv3 | 4 jogos jogáveis; bugs gráficos/áudio |
| **source-recomp** | Portal 2/HL2/Portal, i386 Linux ELF | objdump + semântica à mão → C | **mtld3d** nativo + OpenGL fallback | SDL/OpenAL (DSP no guest) | GPLv3 | 2 jogos “playable”, iPhone; muito maduro |
| **DOOM-Recomp** | DOOM 2016, x86-64 Windows | Recomp-Framework (Capstone+LIEF) → C | Vulkan→KosmicKrisp (Mesa patchado) | XAudio2 + reverb próprio | MIT | 1 jogo completo; repo de 15/11, sem CI |
| **Wolfenstein-TNO-Recomp** | TNO, x86-64 | idem | OpenGL 4.1 sobre CGL/Metal | XAudio2 | MIT | começo da campanha |
| **RE1-Remake-Recomp** | RE HD Remaster, x86-32 (MT Framework) | Recomp-Framework `win32` (Capstone+LIEF) → C + 99 `@call` reescritos | **Metal nativo** (`mtl_render`), D3D9 contornado | XAudio2 2.9 em CoreAudio | MIT | 1 commit; 32k funções; 3.152 shaders; port completo (README) |
| **macIV** | GTA IV, x86-32 | `recomp_lift` (binário, linhagem x86recomp) | Metal próprio + liberty-pro-max (GPL-3.0) | Miles/DS3D/EAX 1–3 | **sem licença no repo** | 100+ FPS, 27 commits |
| **macVC** | Vice City | reVC (decompilação nativa) | ANGLE GLES→Metal | OpenAL | **sem fonte, binário** | só download; risco GPL |
| **macMirror** | Mirror’s Edge, x86-32 UE3 | RunnerRecompiled (LLVM MC) → C | D3D9→Metal via dxbc-spirv+SPIRV-Cross (13k linhas) | OpenAL + EFX parcial | notices MIT, sem licença própria clara | 5 commits, sem CI |
| **darksouls-mac** | Dark Souls PTDE, x86-32 | x86recomp (fork `darksouls`) | Metal (x86recomp + fixes do fork) | FMOD como módulo guest → DSound (DS3D real; sem DSFX/EAX) | MIT | 116k funções; 30 fps estável; primeiras áreas |
| **SwARc** | framework x86/PPC/A64 | Zydis → C++ | D3D9 (FFP+SM1–3) + Metal em forks | **DS3D + EAX 1–3 (via Miles) + FDN** | MIT | `x86recomp` é snapshot ancestral; usado por macIV/darksouls via forks |
| **mtld3d** | backend D3D9 | — | **D3D9→Metal (361k LOC, 4.496 testes)** | — | zlib | 26 jogos; nativo em fork/PR |

### 4.1 Scorecard por aspecto

Nota = capacidade **entregue e exercitada**, não qualidade absoluta. “—” = não se aplica
(ex.: backend gráfico não tem lifter).

| Projeto | Lifter | Win32/PE/SEH | Cobertura/fallback | Build | Shims | Gráficos | Shaders | Áudio | Testes/CI | Instalação | Licença |
|---|---|---|---|---|---|---|---|---|---|---|---|
| **Nosso** | 3 | 3 | **4** | 4 | 4 | 3 | 2 | 2 | 3 | **5** | **5** |
| **source-recomp** | 4 | 2 | 4 | **5** | 4 | **5** | **5** | 3 | **5** | 4 | **5** |
| **DOOM/Wolf (framework)** | 4 | 4 | 2 | 3 | 4 | 4 | 3 | 4 | 2 | 4 | **5** |
| **RE1 (framework win32)** | 4 | 4 | 2 | 3 | 4 | 4,5 | **5** | 3,5 | 1,5 | 4 | **5** |
| **macIV** | 4 | **5** | 2 | 2 | **5** | 4 | 4 | **5** | 2 | 4 | 1 |
| **macMirror** | 4 | 3 | 2 | 4 | 3 | 3 | **5** | 2 | 1 | **5** | 3 |
| **darksouls-mac** | 4 | **5** | 2 | 3 | **5** | 3,5 | 3 | 4 | 2,5 | 4 | **5** |
| **SwARc** | **5** | **5** | 2 | 3 | 4 | 4 | 4 | 4,5 | 3 | — | **5** |
| **mtld3d** | — | — | — | 4 | — | **5** | **5** | — | **5** | — | **5** |
| **macVC** | 1 | 1 | 1 | 1 | 1 | 2 | 1 | 1 | 1 | 4 | 1 |

Leituras: (a) ninguém é 5 em tudo; (b) o nosso diferencial é instalação/licença/fallback,
e o nosso buraco é áudio/shader; (c) `source-recomp` e `mtld3d` são os tetos em
gráficos; `SwARc` é o teto em runtime Win32 e áudio; `source-recomp` é o
teto em verificação; (d) o `RE1` é o teto em “32-bit D3D9 → Metal” entre os ports
jogáveis, mas paga com cobertura fatal e ausência de fallback.


---

## 5. Pipeline de recompilação estática

### 5.1 Emissores lado a lado

> A coluna `SwARc` descreve o core x86/Win32 atual. O `x86recomp` é um snapshot
> ancestral (25/10, 0 commits próprios); os forks `aplaino/x86recomp` (branch
> `darksouls`, com Metal/SEH) e o kit do `macIV` são tratados nos respectivos ports.

| Aspecto | Nosso `emit.py` | `source-recomp` `lift.py` | `SwARc` | Recomp-Framework `recomp64.py`/`recomp_w32.py` | `macMirror` `lift.py` | `macIV` `recomp_lift` |
|---|---|---|---|---|---|---|
| Entrada | P-code (Ghidra) | ELF i386 + objdump | PE (Zydis) | PE (Capstone+LIEF) | PE32 (LLVM MC) | PE (Ghidra symbols) |
| Decoder | Ghidra/Sleigh | texto do `objdump` + regex | Zydis | Capstone 5.0.6 | LLVM MC via ctypes | binário próprio |
| IR | P-code | nenhuma | nenhuma | nenhuma | nenhuma | nenhuma |
| Saída | C | C | C++20 | C | C | C++ |
| Granularidade | 1 função C, label/instrução | 1 função C, label/instrução | 1 função C++, labels | 1 função C, labels | 1 função C | 1 função C++ |
| Flags | por byte, liveness entre calls | 6 flags + prova ABI (re-lift conservador) | EFLAGS empacotado, fold | `cf/zf/sf/of/pr` locais + DCE | lazy + fixpoint entre calls | EFLAGS empacotado |
| x87 | `double` (TOP por mnemônico) | `double` + TOP/tags | **80-bit exato (SoftFloat extF80)** | subset, sem AVX/SSE4.2 | `double` + ftop/ftag/fcw/fsw | 80-bit SoftFloat 3e |
| Cobertura | `emit_report.json` + gaps TSV | **fail-closed + censo de 100% das formas** | `lift_report.txt` | contagem | não | `--flags-check` |
| Alvo não compilado | **Unicorn fallback** | trap (aborta) | **fatal** | abort | fatal | fatal |
| Build | TU por `entry>>15`, cache por hash | shard 128 KiB, cache por hash | shards | shards | shards + cache | 309 TUs, sem cache |
| Verificação | difftest Unicorn (amostrado) | 273 `RT_CHECK`, testes de formas reais, UBSan | oráculo por instrução (milhões de casos) | fuzzers diferenciais | 2 testes Python | oráculo Unicorn por função nativa |

### 5.2 Quem é mais avançado em quê

**Correção semântica de ISA.** `SwARc` é o mais forte: x87 exato em 80 bits
(SoftFloat `extF80`, com PC/RC/status), SSE/AVX com regras de NaN do x86, e um oráculo
que compara imagens `fnsave` inteiras. Para um engine como o Gamebryo, que usa x87 em
toda parte, isso é a diferença entre “passa nos meus testes” e “é bit-exato”. O nosso
`double` é uma aproximação deliberada (o CRT da MSVC configura 53 bits), e o próprio
upstream admite que não é x87 completo.

**Verificação e disciplina de cobertura.** `source-recomp` é referência: geração
fail-closed (instrução não suportada = erro na geração, não emulação silenciosa), censo
de 100% das 115.745 funções descobertas e 586 formas de instrução, `progress.py
--compile-forms` compilando um exemplo de cada forma, 273 testes de runtime e CI com
UBSan. É o oposto do nosso “pula a função inteira para o Unicorn”: nós somos mais
*ship-able*, eles são mais *provables*.

**Descoberta e recuperação de fluxo.** O Ghidra faz o trabalho pesado por nós (jump
tables, no-return, CRT operation tables, entradas secundárias). O `source-recomp` não
tem `.eh_frame`/recursive descent e depende de símbolos; o `SwARc` usa Ghidra
`functions.tsv` + manifesto + fixpoint. O Recomp-Framework usa `.pdata` e varredura de
`lea`/relocations. O nosso `extra_entries` (6.868 no FNV, 6.385 no Oblivion) mostra que
essa recuperação é material — é uma vantagem nossa, não um débito.

**Iteração/build.** Empate técnico com `source-recomp` e `macMirror`: TU por faixa de
endereço estável + cache por hash de conteúdo/compilador/flags. O `source-recomp` vai
além com `generation key` e ordem de link por perfil; o `macIV` não tem cache nenhum
(5–15 min por install).

**Multi-jogo.** Nós somos o único com 4 jogos do mesmo engine unificados; o
Recomp-Framework tem 3 (DOOM/Wolf 64-bit, RE1 32-bit, engines diferentes); o
`source-recomp` tem 3 da mesma engine. Isso importa: a pipeline é provada em variações
de ABI/compilador (MSVC 2006 vs 2011), de bitness (32/64) e de uso de D3D9.

### 5.3 `emit.py` vs os outros: vantagens e desvantagens

Vantagens do nosso emissor:

- **Contrato de entrada limpo.** Consumimos P-code, não texto de disassembler. Isso
  elimina uma classe inteira de bugs de parsing (o `source-recomp` mantém ~121 KB de
  regex sobre `objdump`; o `macMirror` decodifica bytes à mão para branch/target).
- **Fallback que embarca.** Função não emitida vira stub Unicorn e o jogo continua. É a
  razão pela qual 4 jogos rodam apesar de cobertura imperfeita. Nenhum dos outros tem
  isso (todos abortam ou travam).
- **Multi-jogo e integração.** 4 perfis, symbols pré-computados, DRM strip, GOG/Steam,
  script extender, launcher — nada disso existe nos concorrentes.
- **Simplicidade.** 843 linhas contra 1.600–2.400 dos outros. Custo de manutenção baixo.

Desvantagens concretas:

- **x87 aproximado.** `double` + TOP por mnemônico; sem PC/RC completos, sem exceções,
  sem tags vazias. Jogos que dependem de precisão estendida (ou de `fnstsw` após
  operações) podem divergir. O `SwARc` resolve isso; nós não.
- **Sem SEH real.** `RaiseException` é stub que avisa (`shims_text.c`); sem `fs:[0]`,
  sem `__try`, sem C++ EH. Mods/edge cases que usam SEH quebram.
- **Flags por byte.** Funciona, mas custa tráfego de memória; o `SwARc` empacota um
  EFLAGS e mede ~2,7% de frame time e 44% menos conflitos store→load.
- **Sem `musttail`.** Tail calls viram chamada + `return`; o `SwARc` usa `musttail`.
- **Sem oráculo por instrução.** Nosso difftest é amostrado por função; o `SwARc`
  compara cada forma encontrada no EXE, bit a bit.
- **Fences em todo acesso.** `acquire/release` em cada load/store guest (exceto stack);
  o `SwARc` usa acesso simples + fences nos pontos de sincronização. Pode custar CPU.
- **`__int128` como modelo de valor.** Correção primeiro, mas paga em código gerado e
  em otimização; o `SwARc` usa slots de 8 bytes + fast paths.

### 5.4 Vale trocar de emissor?

**Não.** A troca é (b) migração grande, não (a) drop-in:

- O lifter é a menor parte. O produto é o runtime/HLE: os nossos 13,4 mil linhas de
  shims, o `script_ext`, o D3D9/Metal e os 4 perfis teriam de ser re-portados para o
  modelo do `SwARc` (`Ctx`, `com::Object`, `gfx::Device`, `platforms/win32`).
- O `SwARc` **não tem fallback**: toda função não liftada é fatal. O nosso débito de
  descoberta (entradas extras, setjmp, resume sites) viraria bloqueio de release.
- Divergência semântica: CPUID fixo, x87 exato, flags empacotadas — tudo isso muda
  resultados onde o `double` “por acaso” funcionava. Precisaríamos do oráculo primeiro.

Estimativa: **8–14 semanas** para trocar (lifter 2–3, runtime/HLE 4–6, SEH/TLS/COM 2–3,
validação 2–3), com risco de regressão alto. O retorno esperado é correção em x87/SEH,
não features.

### 5.5 O que eu copiaria do emissor (sem trocar)

| Item | Origem | Esforço | Ganho |
|---|---|---|---|
| Censo fail-closed + `--compile-forms` (uma amostra de cada forma compilada e executada) | `source-recomp` | M (3–5 d) | Transforma “compilou” em “toda forma foi exercitada”; acha buracos antes do usuário |
| Oráculo por instrução no estilo `forms.s`/`fnsave` | `SwARc` | M (1–2 sem) | Fecha a confiança em x87/SSE; base para qualquer mudança de backend |
| EFLAGS empacotado + fold no spill | `SwARc` | S–M (3–5 d) | ~2–3% de frame time, menos conflitos |
| `musttail` em tail calls + loads de spin-loop com acquire | `SwARc` | S (3–5 d cada) | Performance em código de engine |
| Modelo exato de x87 atrás do tipo `F` (fast path em double + fallback SoftFloat) | `SwARc`/`macIV` | L (2–3 sem) | Só se aparecer bug de precisão; hoje não é o gargalo |
| SEH (`fs:[0]`, `RaiseException`, unwind) | `SwARc` | L (2–3 sem) | Necessário para mods/edge cases; não para o jogo base |
| Manifest `replace`/`hook`/`@call` em tempo de lift | `macIV`/RE1 | M (1–2 sem) | Fixes de jogo sem editar C gerado (hoje temos `script_ext_patches.py`) |
| Loop trap→root (descobrir alvo não compilado e realimentar) | `source-recomp` | S (1 d) | Já temos `extra_entries`; falta o loop automático |

### 5.6 O caso RE1: recompilar e **reescrever os call sites**

O `RE1-Remake-Recomp` é um dos casos mais próximos do nosso entre os ports jogáveis:
**32-bit Windows, D3D9, Metal nativo** (MT Framework, não Gamebryo). Ele usa o alvo
`win32` do Recomp-Framework, que foi escrito **para este port** (o README do RE1 diz
isso; a PR #12 do framework, para Blacklight/UE3, é posterior e é uma variante).

- **Tradutor:** `framework/win32/tools/recomp_w32.py` (88 KB, Capstone 5.0.6 + LIEF
  0.16.6) → C. Cerca de **32.000 funções**; 8 GPRs; `fs:` = TEB/SEH; sem `.pdata`/relocs
  (imagem MSVC `/FIXED`), descoberta por entry point, call targets e ponteiros de código
  em seções de dados alinhados a 16 bytes; jump tables absolutas (`jmp [idx*4+table]`);
  imports por IAT com shims stdcall; x87/SSE viram float nativo/NEON, com `fsw` para os
  idiomas `fnstsw ax`/`sahf`.
- **Guest:** janela de 4 GiB em `GUEST_BASE` (o `__PAGEZERO` do arm64 reserva os 4 GiB
  baixos, então a imagem não fica no endereço original); heap, stacks e TEBs saem dali;
  a janela nunca é remapiada depois do boot (só `mprotect`/`madvise`), porque um
  `MTLBuffer` envolve a memória guest inteira.
- **O truque central:** em vez de emular D3D9 inteiro, o port **reescreve 99 call sites**
  de D3D9/D3DPERF (`patches.txt`, `ADDR @call N_s_*`) para código nativo, e substitui **a função
  de replay de draw packets do engine** (`F_7bc8a0` → `N_replay`). O engine continua
  rodando; os objetos D3D que ele guarda viram *tokens* cujas vtables **trapam** — um
  call site não reescrito falha alto e com endereço (`RT_RN_STRICT=1` para parar no
  primeiro). Em **shadow mode** (`RT_METAL_SHADOW=1`), o caminho D3D9 original roda
  (DXVK) e o Metal renderiza os mesmos frames numa segunda janela, para comparação.
- **Shaders:** os 3.152 shaders SM3 do jogo são convertidos **em build time** por
  `framework/win32/tools/sm3msl` (`dxbc-spirv` SM3 → SPIR-V → SPIRV-Cross → MSL), com
  binding fixo (buffers 0–15 = vertex streams; 16+k = constant buffers; texture/sampler
  por registro) e um `metallib` + tabela por hash de bytecode.
- **Renderizador:** `src/render/` (1.268 linhas) decodifica os pacotes de draw do
  MT Framework direto para a API `mtl_render` (valores Metal, não D3D): alvos, viewport,
  scissor, estados, texturas, buffers; otimizações de GPU tile (clear dobrado no próximo
  passe, depth scratch on-chip, passe full-screen sem load). `rn_sites.c` implementa os
  99 call sites; `rn_draw.c` o replay.
- **Build/entrega:** unwrap de SteamStub32 (`tools/unwrap_steamstub32.py`), extração dos
  shaders do `nativePC/sa/DX9`, `make gen`/`make boot`/`make app`, instalador Swift do
  framework (como DOOM/Wolf), NSR/Steam Play opcional.
- **Cobertura:** **sem fallback** — função não liftada é fatal; o port compensa com
  patches explícitos e trapping de slots. Testes: `win32/tests` (shader D3D9, fuzzers
  w32/x87) e o shadow mode; sem CI no repo.
- **Tamanho real:** o repo do RE1 é fino (1.268 linhas em `src/render/` + 100 linhas de
  patch); o valor está no framework (MIT, ~300 KB de runtime `win32`) e no trabalho de
  RE do MT Framework.

**O que isso significa para nós:** o RE1 mostra que um port 32-bit D3D9 “sério” pode
**contornar o D3D9** no hot path e falar Metal diretamente, desde que você (a) entenda
os pacotes de draw do engine e (b) aceite falhar alto em cada call site não coberto. É o
oposto do nosso modelo (emular D3D9 e traduzir no draw) e do mtld3d (implementar D3D9
inteiro). Para Gamebryo, o nosso modelo já funciona e não há ganho imediato em decodificar
pacotes; o que vale importar é o **conversor de shader em build time**, o **shadow
mode** para A/B e a disciplina de **call site trapping**.

## 6. Shims e runtime

### 6.1 Arquiteturas de import

| Projeto | Como resolve import | Assinatura | DLL/ordinal | Observação |
|---|---|---|---|---|
| Nosso | tabela `ShimTable` por DLL, IAT → thunk | `RET(c, hr, nargs)` (stdcall, limpa a pilha) | sim, por tabela | simples e correto para Win32 |
| `source-recomp` | `rt_dynamic_import("Interface::Method")` + cadeia nome→provider→rota, memoizada | **sem checagem** (lê `rt_arg32` por índice) | **não** (namespace flat) | elegante para ELF; quebra em Win32 |
| `SwARc` | HLE por região + tabela exata | sim, por função | sim | modelo Win32 completo |
| Recomp-Framework `win32` (RE1) | `gimports[]` IAT slot → nome → `I_<dll>_<name>`; stdcall pops | sim | sim | table-driven; COM via `com32` |
| `macMirror` | IAT → thunk (`RT_THUNK_BASE`) | sim | sim | 470 exports demand-driven |

Nosso modelo é o mais próximo do “certo” para Win32 (stdcall, DLL, ordinal). O que falta
é o **trap por nome** quando o import não existe: hoje um import desconhecido tende a
retornar 0 silenciosamente. O `source-recomp` trap por nome é uma boa ideia, mas o
namespace flat deles não serve para Win32; precisaríamos de `(dll, nome, ordinal)`.

### 6.2 Memória, threads, SEH, TLS

| Aspecto | Nosso | `source-recomp` | `SwARc` | Framework `win32` (RE1) |
|---|---|---|---|---|
| Guest | 4 GiB em `0x300000000000`, ponteiros de 32 bits | 4 GiB, ponteiros `uint32` | 4 GiB (win32) | 4 GiB em `0x10000000000` (win32) |
| Threads | pthreads + shims de sync | 1:1 pthreads + “guest gate” global | 1:1 + TEB | 1:1 + TEB |
| SEH | **stub** | não (ELF) | **completo** (`fs:[0]`, unwind) | `fs:[0]` no win32 (`cpu32.h`/`recomp_w32.py`); C++ EH no 64-bit |
| TLS | TEB/slots (shims) | `gs:` + TCB | TEB + slots | TEB/gsbase |
| Ordem de memória | acquire/release em todo acesso | acquire/release no gate | TSO com opções | TSO (`RT_TSO`) |
| Handles | guest handles + tabelas | handles deliberadamente não mapeados | handles | handles |

O ponto fraco nosso é SEH. O ponto forte é o fallback e a integração.

### 6.3 O que é difícil de transplante

- **COM de 32 bits ↔ objetos de 64 bits.** O `source-recomp` resolve com proxies de
  16 bytes `{vtable guest, tag, host ptr}` e `gen_d3d9.py` (649 linhas + 2.085 geradas).
  O `SwARc` resolve com `com::Object` e HLE por vtable. Copiar o gerador do
  `source-recomp` é viável (GPLv3 compatível), mas ele assume cdecl/Linux; o nosso
  `com.c` já faz stdcall. Adaptação: M.
- **Memória de `Lock`.** Qualquer backend que aloque internamente (mtld3d, SwARc, DXVK)
  precisa devolver ponteiros que o guest de 32 bits possa desreferenciar. Nosso modelo
  atual evita o problema porque os recursos vivem na memória guest. As duas soluções
  prontas: **staging** no guest (o `d3d9_bridge.cpp` do framework copia no `Lock` e de
  volta no `Unlock`) e **`alloc_app`** (o mtld3d aloca a memória de `Lock` em páginas
  que o host mapeia na janela guest, como o fork do `source-recomp` faz). Trocar de
  backend reabre esse problema (ver §7.2).
- **SEH/TEB.** Só o `SwARc` tem; importar significa adotar `Ctx`/unwind dele.
- **Compiladores/deps.** `glslang`+SPIRV-Cross (~26 MB estáticos), Rust/cargo (mtld3d),
  Mesa patchado (KosmickKrisp), LLVM dylib (macMirror). Nós já dependemos de clang e
  Unicorn; adicionar Rust é aceitável; Mesa é um salto de manutenção.

---

## 7. Gráficos

### 7.1 O nosso backend

`d3d9.c` (1.347) implementa um D3D9 de objetos guest: vtables geradas a partir de
`gen/d3d9_methods.h`, recursos em memória guest, estado no device. `d3d9_metal.m`
(2.144) consome `D3DState` por draw e traduz para Metal: texturas 1:1, buffers estáticos
+ ring por frame, pipelines por (vs, ps, layout, formatos, blend, samples), 4 RTs,
MSAA, formatos, queries, present com LSFG/MetalFX/SMAA/FXAA/gravação. `sm2msl.c` (715)
traduz DXSO SM1–3 para MSL, incluindo fluxo (IF/LOOP/REP/CALL), endereçamento relativo,
`texld*`, `mova`, `sincos`, etc.

Forças: controle total do present (frame generation, upscaling, AA, gravação), recursos
na memória guest (Lock trivial), integração com `FNVSurface`/`FNVDisplay`, 4 jogos.

Fraquezas: `sm2msl` é pequeno e sem testes; `QueryInterface` devolve `this` para
qualquer IID (identidade COM falsa); **não há D3D9Ex** (os 4 jogos base não pedem, mas
mods/overlays podem); `SetTextureStageState` e
fixed-function são parciais; cobertura de formatos/casos é bem menor que a do mtld3d.
O bug das “grid lines” na água era half-pixel no backend (não shader), o que mostra que
a maior parte dos bugs é de integração/semântica fina, não de tradução de shader.

### 7.2 `mtld3d`

**O que é.** Implementação de D3D9 sobre Metal em Rust, dividida em lado PE (API,
captura de estado, `windows/`, 273.758 linhas) e lado Unix (threads, tradução para
Metal, `unix/`, 87.464 linhas). Shader SM1–3 + fixed-function → MSL próprios
(`windows/core/src/dxso/`, ≈20 mil linhas, 330 testes). 4.496 testes no total.

**Maturidade.** 26 jogos na lista oficial (testados sob Wine), incluindo:

| Jogo | Estado no mtld3d |
|---|---|
| World of Warcraft 1.12 / 3.3.5 | joga (alvo primário) |
| Half-Life 2 / TF2 | joga (D3D9Ex) |
| GTA IV | joga |
| Fallout 3 | “New Game starts” (Wine), perfil `fallout3` |
| Fallout: New Vegas | “New Game starts” (Wine), perfil `falloutnv` |
| Oblivion | opções funcionam, **trava depois de carregar um save** (Wine), perfil `oblivion` |

Os perfis são ouro para nós: eles codificam o que já descobrimos na marra —
`adapter.spoof=nvidia` para FO3/FNV/Oblivion (o FO3 só liga “3.0 Lighting” com prefixo
`nv`/`ati` e `PS20Caps.NumInstructionSlots > 255`; o FNV crasha depois do intro sem
identidade NVIDIA; o Oblivion escolhe nível de shader pelo prefixo do Driver). Nós já
fazemos spoof de NVIDIA e caps 512/32 no `d3d9.c`, mas o mtld3d tem o conhecimento
documentado e testado.

**Cobertura.** D3D9Ex completo, 4 RTs independentes, MSAA 2/4/8, ATOC/A2M1, DXT/ATI1/
ATI2, volumes, cubemaps, YUV/NV12, INTZ/DF16/DF24, RESZ, Fetch4, gamma ramp, modos,
multithread (`D3DCREATE_MULTITHREADED`), frame latency, MetalFX, HDR. Não implementa:
point fill, alguns casos de depth dinâmico/`render.scale`, `ComposeRects` etc. (falham
“cleanly”).

**O build nativo (o ponto crítico).** O mtld3d foi desenhado para ser o `d3d9.dll` do
Wine. Para um host recompilado, é preciso um “native host”:

- **`feat/native-host` (o que o `source-recomp` pina hoje):** `kanapitsas/mtld3d`
  @ `101f37d`, 14 commits sobre o `main` **do fork** (que parou em 26/10, v0.15.1) —
  ou seja, **46 commits atrás do `main` do `athei`** (25/11). Adiciona `native/` (crate
  `d3d9metal`) e `native/include/d3d9metal.h`, com o contrato: `metal_layer(hwnd)`,
  `alloc_app/free_app` (memória que o guest pode desreferenciar, usada para `Lock`),
  `blocking_begin/end` (libera o gate guest em esperas), `vendor_id/device_id`,
  `cache_dir`, `modes`; exporta `d3d9metal_init`, `d3d9metal_Direct3DCreate9` e
  `Direct3DCreate9Ex`.
- **`feat/native-d3d` (head da PR #1276, não mergeada):** **4 commits à frente do
  `main` atual, 0 atrás**; build `libd3d9.dylib` para `aarch64-apple-darwin`, sem Wine,
  com `NSView` como janela, exportando só `Direct3DCreate9/Ex`. Fullscreen é recusado
  (o host manda), cursor/`GetDC` ficam limitados, sem subclass de janela. **Não resolve**
  a memória de `Lock` de guest de 32 bits: `#1248` segue aberto.

**O que ganharíamos:** correção D3D9 muito superior (formatos, fixed-function,
shaders, queries, Ex), shader cache em disco, multithread de device, perfis prontos,
e provavelmente performance (o `source-recomp` mede 122 fps vs 81 do OpenGL no mesmo
mapa).

**O que perderíamos ou teríamos de reimplementar:**

- LSFG 3.1 / frame generation, MetalFX Spatial, SMAA/FXAA, gravação de vídeo, limite de
  FPS e overlays — tudo vive no nosso `d3d9_backend_present`. O mtld3d tem MetalFX e
  HDR, mas não LSFG nem o nosso pós-processamento.
- Nosso `D3DState`/`FNVSurface`/`d3d9.c` (1.347 linhas) seria substituído por um bridge
  guest COM ↔ objetos host (o gerador do `source-recomp` é a referência).
- 4 jogos teriam de ser revalidados; Oblivion tem um hang conhecido no mtld3d.

**Custo estimado:** ver §12 — MVP FO3/FNV em **8–12 semanas**, migração completa em
**12–20 semanas**. O caminho de menor retrabalho é o híbrido: mtld3d `feat/native-d3d`
+ patch de host services + bridge do Recomp-Framework, com o `source-recomp` como
especificação (não como runtime).

### 7.3 `source-recomp` já usa mtld3d? (resposta direta)

**Sim, hoje, como renderer padrão.** Evidências:

- `docs/d3d9-bridge.md`: “The library is mtld3d … built without Wine through a native
  host linkage that is not upstream yet (see #1193)”; “in game since 30 October”;
  122 fps vs 81; no iPhone, 71–77 vs 60.
- `setup.sh`: `MTLD3D_URL="https://github.com/kanapitsas/mtld3d.git"`,
  `MTLD3D_REV="101f37d3d45c760e95e20176f758b9d309c23885"`, build com
  `cargo build --profile production`, bundle de `libd3d9metal.dylib`, fallback OpenGL
  (`P2_RENDERER=opengl`).
- `runtime/d3d9/d3d9metal.h` é “an additive copy of mtld3d's native/include/d3d9metal.h”.
- A PR [#1276](https://github.com/athei/mtld3d/pull/1276) (“Build d3d9 as a native macOS
  library”, de `kanapitsas`) **continua aberta** (não mergeada; `mergeable_state:
  clean`). O branch dela é o `feat/native-d3d`, que é o mais atual (main + 4 commits).
  A issue [#1193](https://github.com/athei/mtld3d/issues/1193) (aberta) é o
  guarda-chuva; a [#1248](https://github.com/athei/mtld3d/issues/1248) é o bloqueio de
  memória de `Lock`.

Ou seja: **o `source-recomp` não está “esperando” o upstream — ele já embarca um fork
pinado e auditável**, mas esse pin está **46 commits atrás** do main atual. A PR é para
reduzir o delta e permitir que outros hosts usem sem fork; **não existe “branch do
merge”** — o que existe é o `feat/native-d3d` (head da PR, atual) e o `feat/native-host`
(pin antigo do source-recomp).

### 7.4 A alternativa nativa: `SwARc` + `liberty-pro-max`

O `SwARc` (MIT; o `x86recomp` é seu snapshot ancestral) tem um HLE Win32 de 32 bits com D3D9 próprio:
`hle/d3d9.cpp` + `d3d9_draw.cpp` + `d3d9_resource.cpp` (front-end, fixed-function via
`gfx::Device` com semântica D3D7, SM1–3 via `hlsl/` → GLSL → SPIR-V → MSL) e
`gfx/gpu_device.cpp`/`d3d9_device.cpp`. O backend Metal **não está no main do
`SwARc`**: ele vive em forks — `aplaino/x86recomp` branch `darksouls`
(`gfx/metal_device.mm`, 4.725 linhas, MIT) e `liberty-pro-max` (GPL-3.0, GTA IV).
É o stack do GTA IV do `macIV` (100+ FPS) e do `darksouls-mac`.

Prós: nativo por construção (sem Wine), guest de 32 bits, recursos em memória guest,
MIT/GPL-3.0 compatíveis com o nosso GPLv3, áudio DS3D/EAX no mesmo pacote.
Contras: é um runtime inteiro, não uma lib; o backend Metal exige adotar um fork;
sem MSAA no HLE (GTA IV usa SMAA/TAA; Dark Souls idem); sem state blocks; adotar
significa substituir nosso D3D9 + parte do runtime (XL).

### 7.5 Os outros backends

- **Recomp-Framework `win32` (RE1):** alvo de 32 bits real (`win32/recomp_w32.py`,
  88 KB; `cpu32.h`, janela de 4 GiB), COM 32→64 (`com32`) e **duas** peças de gráficos:
  (a) `mtl_render.m` (106 KB), uma API Metal “engine-facing” que o port do RE1 usa
  decodificando os draw packets do MT Framework, com `sm3msl` (3.152 shaders em build
  time), otimizações de GPU tile e shadow mode; (b) `d3d9_bridge.cpp` (33 KB), um bridge
  D3D9 COM completo para um host 64-bit (DXVK nativo hoje; “qualquer d3d9 com a mesma
  ABI, como um Metal, depois”), com staging de `Lock`. A PR
  [#12](https://github.com/NightSightProductions/Recomp-Framework/pull/12) (28/11,
  7.089 linhas, aberta) é uma variante para UE3/Blacklight. **O `win32` não é mais
  “teoria”: o RE1 é um port completo que o usa** — mas o caminho do RE1 contorna o D3D9
  em vez de implementá-lo.
- **`macMirror`:** D3D9→Metal de 13.040 linhas via `dxbc-spirv` (SM3) →
  SPIR-V → SPIRV-Cross → MSL, com state blocks reais, occlusion queries, PSO key +
  `MTLBinaryArchive`, prewarm por mapa. **Sem fixed-function T&L/lighting** (só SM1.1–
  3.0). O caminho de shader é o mais sério entre os “caseiros” e é reutilizável via
  upstream (`dxbc-spirv` + SPIRV-Cross, MIT/Apache-2.0).
- **`macIV`:** backend Metal do `liberty-pro-max` (GPL-3.0): 16,7 mil linhas, DXSO/
  HLSL→GLSL→SPIR-V→MSL, PSO archive, prewarm, sem MSAA (usa SMAA/TAA/MetalFX),
  “composite redirect” caro em 3440×1440. É a prova de que um backend próprio de
  32 bits dá conta de um jogo grande.
- **`macVC`:** binário fechado (reVC + ANGLE), sem fonte; nada a reaproveitar.
- **`darksouls-mac`:** usa o fork `darksouls` do `x86recomp` (snapshot ancestral do
  `SwARc`), e é um dos casos
  mais próximos do nosso: 32-bit D3D9, 116 mil funções, 8,4 M instruções, x87 exato, sem
  interpretador (gap = fatal com VA), e um Metal renderer (`gfx/metal_device.mm`,
  4.662 linhas) que precisou de trabalho específico de jogo — occlusion queries,
  `GetRenderTargetData`, gamma ramps, `D3DXCreate(Cube)Texture`, COLOR2–3, pixel shader
  com depth write sem depth target, e depth-stencil lido como shadow map por comparação
  (`R_SHADOW`). O caminho de shader é SM1.1–3.0 (bytecode ou HLSL do D3DX) → GLSL 4.50
  → glslang → SPIR-V → SPIRV-Cross MSL 2.1, com varying locations fixas (qualquer VS
  combina com qualquer PS). Não tem MSAA (rejeita no `CheckDeviceMultiSampleType`),
  nem state blocks (vtable apenas), e occlusion query responde “sempre visível”.
  Renderiza a cena em 3072×2160, 4096² de sombra, SMAA e 16× AF, a 30 fps com 7,7 ms de
  GPU nos defaults (vs 13,1 fps do CrossOver/wined3d no mesmo save). Limitações
  assumidas: reflexos de água com clip plane e sombras sem PCF. É a prova de que o stack
  SwARc dá conta de um jogo 32-bit D3D9 grande — e de que sempre há trabalho por
  jogo (nenhum backend “pronto” cobre tudo).

### 7.6 O caso RE1: contornar o D3D9

O RE1 não implementa `IDirect3DDevice9`: ele **reescreve os 99 call sites** de D3D9/D3DPERF do
engine para nativos e **substitui o replay de draw packets** do MT Framework
(`F_7bc8a0`) por um decodificador que fala `mtl_render`. Os objetos D3D que o engine
guarda viram tokens com vtables que trapam; qualquer call site esquecido falha com
endereço. Em `RT_METAL_SHADOW=1`, o caminho D3D9 original roda em paralelo (DXVK) e o
Metal desenha os mesmos frames numa segunda janela — um A/B de renderer embutido.

Shaders: os 3.152 shaders SM3 são convertidos **em build time** por `sm3msl`
(`dxbc-spirv` SM3 → SPIR-V → SPIRV-Cross → MSL), com binding fixo e tabela por hash;
o runtime não traduz shader. O renderer aplica otimizações de GPU tile (clear dobrado
no próximo passe, depth scratch on-chip, full-screen sem load), o que é exatamente o
tipo de coisa que um backend “genérico” como o nosso/mtld3d não faz.

| Arquitetura | Quem | Como o D3D9 é tratado | Prós | Contras |
|---|---|---|---|---|
| **Estado D3D9 → draw** | Nós | implementa a API e traduz no draw | genérico, 4 jogos, present custom | superfície enorme, bugs de semântica fina |
| **API D3D9 completa** | mtld3d, macMirror, macIV, SwARc | implementa `IDirect3D9/Device9` | jogo “vê” D3D9; reuso | muito código; formatos/edge cases |
| **Bypass + packet replay** | RE1 | reescreve call sites e decodifica pacotes do engine | performance/controle máximos; menos API | específico do engine; falha dura; exige RE |

Para nós, o modelo “estado D3D9 → draw” continua o mais racional (4 engines, mods,
ENB). O que o RE1 oferece de reaproveitável é o **`sm3msl` em build time**, o **shadow
mode** e a ideia de **trapping de call sites** para achar lacunas — não o packet replay.

### 7.7 Matriz de decisão gráfica

| Opção | Ganho esperado | Custo | Risco | Licença |
|---|---|---|---|---|
| A. Manter backend, corrigir bugs | Baixo–médio | S–M | Baixo | — |
| B. Trocar `sm2msl` por conversor em build time (`sm3msl`/dxbc-spirv+SPIRV-Cross, como RE1/macMirror) | Médio–alto (shaders testados) | M–L | Médio (binding model) | MIT/Apache |
| C. mtld3d atrás de flag, 1 jogo | Alto (correção D3D9) | L (6–10 sem) | Médio-alto (Oblivion hang, present) | zlib |
| D. Stack SwARc (x86recomp)/liberty | Alto (nativo, provado em GTA IV) | XL | Alto (substituir runtime) | MIT + GPL-3.0 |
| E. Bypass D3D9 + replay de packets (estilo RE1) | Alto (perf/controle; tile opts) | XL | Alto (RE do engine; falha dura) | MIT |

Recomendação: **A+B agora, C como projeto paralelo com A/B**, D/E só se houver um motivo
estratégico (ex.: Gamebryo packet decoding para performance extrema).

---

## 8. Áudio

### 8.1 O caso “intercom do Rivet City sem filtro”

O relato: “o intercom do Rivet City não parece ter o filtro de rádio; parece um NPC
colado no ouvido”.

O que o jogo faz (evidência):

- O `FALLOUT.INI` do próprio usuário (backup `FALLOUT.INI.bak-watertest`, seção
  `[Audio]`) contém:
  `fFilterDistortionGain=-7.5`, `fFilterPEQGain=-15.0`, `fFilterdBAttenuation=11.5`.
- O GECK expõe um checkbox **“Modulates Voice”** em armaduras (capacetes de power
  armor) e o mesmo caminho é usado por intercoms, holotapes e “talking activators”.
- A comunidade documenta o efeito como “audio distortion”: para ouvir melhor, o povo
  zera `fFilterdBAttenuation` ou sobe `fFilterDistortionGain` para ~-0.5; o stock do
  FNV é reportado como ~-18.5/-18.2; o `lStewieAl's Tweaks` tem `bNoAudioDistortion` e
  `bUseFallout3AudioDistortion`; o `JIP LN NVSE` tem `bVoiceModulationFix` que “adiciona
  distorção para talking activators e holotapes”.

Há **duas implementações possíveis**, ambas acionadas por dados e ambas “do jogo”:

**A) O engine anexa efeitos DirectSoundFX (ParamEq + Distortion) ao buffer da voz.**
Evidências a favor: os nomes e as unidades batem exatamente com os efeitos padrão do
DirectSound (`DSFXParamEq`, `DSFXDistortion`); o default de `fGain` do
`DSFXDistortion` é **-18 dB**, e o valor “stock” relatado para `fFilterDistortionGain`
é -18.5/-18.2; há relatos de o efeito existir no Windows e sumir em versões
GOG/Wine — o tipo de dependência de ambiente que uma API do sistema (DSFX) produz e um
DSP interno não. E o nosso `Buf_SetFX` **falha de propósito** (`DSERR_GENERIC`,
`DSFXR_FAILED`), então, se for esse o caminho, o filtro simplesmente não existe no
nosso host.

**B) O engine faz o DSP internamente**, com os ganhos do INI. Evidências a favor: o
flag “Modulates Voice” é um dado do engine; as correções da comunidade são plugins de
engine (`bNoAudioDistortion`), não substituição de DLL; o efeito é descrito como parte
do mixer do jogo.

**Não dá para decidir de fora.** O que dá para afirmar:

- **Não se deve hardcodar um “filtro de rádio” no host.** Nos dois casos o efeito é
  parametrizado por som (ganhos diferentes por arma/helm/intercom) e aplicar um
  low-pass fixo produziria filtro duplo nos sons que já funcionam e divergência entre
  eles.
- **O áudio 3D do nosso shim é comprovadamente inexistente** (“positional parameters
  are accepted and dropped”; getters devolvem zero; listener dummy). Isso,
  independentemente do filtro, explica “parece um NPC colado no ouvido”.
- Se for **(A)**, o fix correto é implementar DSFX (ParamEq/Distortion, e o plumbing de
  `SetFX`/`AcquireResources`/`GetObjectInPath`), não um filtro fixo.
- Se for **(B)**, o fix é descobrir por que o caminho do DSP não roda (capability,
  condição de 3D, INI) — e o host não entra.

Hipóteses, em ordem de probabilidade depois das evidências acima:

1. **DSFX (A)** — o mais consistente com os nomes/defaults e com a variabilidade entre
   sistemas.
2. **Áudio 3D ausente** — contribui em qualquer cenário; um intercom é uma fonte
   posicionada.
3. **DSP interno (B) condicionado a capability** (ex.: 3D/EAU; `bEnableEnviroEffectsOnPC`
   está `0` no INI do usuário).
4. **Bug de tradução** em SSE/x87 dentro do DSP (menos provável: produziria artefato,
   não voz limpa).

### 8.2 O que o nosso shim realmente perde

| Recurso | Nosso estado | Consequência |
|---|---|---|
| `IDirectSound3DBuffer` posição/velocidade/cone/min/max | aceitos e descartados | sem atenuação/pan/cone; vozes soam todas no centro e no volume máximo |
| `IDirectSound3DListener` orientação/posição/fatores | dummy, getters devolvem 0 | sem referência espacial |
| `SetFX` / `AcquireResources` / `GetObjectInPath` | erro; efeitos marcados como falhos | ParamEq/Distortion/Reverb/Echo etc. não existem |
| `CommitDeferredSettings` | no-op | mudanças de 3D nunca aplicadas |
| XAudio2 `SetEffectChain` / `EnableEffect` | no-op (retorna S_OK) | Skyrim: reverb/filtros built-in ignorados |
| XAudio2 reverb COM | objeto dummy | idem |
| Mixer | volume + pan apenas | sem low-pass, sem reverb, sem oclusão |
| Sample rate | resample por interpolação linear | OK, mas sem anti-alias |

O `bEnableEnviroEffectsOnPC=0` sugere que EAX/reverb de ambiente não é o caminho do
intercom no FO3. O que falta é **3D** e, se o trace confirmar, **DSFX**.

### 8.3 Diagnóstico de 30 minutos (antes de escrever código)

1. **Flags do buffer.** O log `[voice] ds_create ... flags=%#x` já existe
   (`FNV_TRACE_VOICE=1`). Procurar `DSBCAPS_CTRLFX` (0x200) e `DSBCAPS_CTRL3D` (0x10)
   nos buffers de voz/intercom. Se `CTRLFX` não aparece, DSFX não é o caminho.
2. **Trace de API.** Instrumentar `Buf_SetFX` (logar `count`, `DSEFFECTDESC.guidDSFXClass`
   e `dwFlags`), `Buf_AcquireResources`, `GetObjectInPath`, `S3_*` (SetPosition/
   SetMinDistance) e `XA2_SetEffectChain` para logar uma vez por buffer. Rodar a cena do
   intercom. GUID de ParamEq/Distortion → caminho (A).
3. **A/B de INI.** Com o jogo rodando, setar `fFilterDistortionGain=-0.5` (ou
   `fFilterdBAttenuation=0`) e comparar. Se o som mudar (mais alto/limpo), o DSP está
   rodando e aplicando ganho; se não mudar nada, o caminho não está sendo executado (ou
   o INI não é lido — há dois INIs, `FALLOUT.INI` e `FalloutPrefs.ini`).
4. **Comparação externa.** Rodar a mesma cena no Windows/Wine (CrossOver + mtld3d ou
   DXVK) e ouvir. Se lá também não tem filtro, é comportamento do jogo/capability; se lá
   tem, é a nossa rota de áudio.
5. **Trace de voz.** O `FNV_TRACE_VOICE` já loga criação/play/stop/seek; adicionar o
   volume/pan e o flag 3D de cada buffer mostra se o intercom é 2D ou 3D.

### 8.4 Quem tem implementação melhor

| Projeto | Stack | O que tem de real | Nota |
|---|---|---|---|
| **SwARc** | DSound 8 + DS3D + Miles 6.1c/6.5 | DSound 8 com 77 handlers e mixer; DS3D com pan/atenuação/rolloff/commit; cones e Doppler armazenados; **EAX 1–3 só no provider Miles** (26 presets, IRs medidos); reverb FDN; mixer RT com ring lock-free; **sem DSFX/EAX no provider DirectSound** e sem XAudio2 | **4,5** |
| **macIV kit** | idem (usa SwARc) | mesmo stack, comprovado em GTA IV | 5 (herdado) |
| **darksouls-mac** | FMOD como módulo guest → DSound do runtime (x86recomp) | não reimplementou o middleware: liftou `fmodex.dll`/`fmod_event.dll`; o FMOD faz o próprio 3D e entrega estéreo ao DSound. O DS3D/EAX do runtime existe, mas não é exercitado por este jogo | 3,5 |
| **Recomp-Framework 64-bit** | XAudio2 2.7 + WASAPI | grafo de effects/sends, XAPOs do guest, `xreverb.c` (184 linhas) compatível com I3DL2 | 4 (64-bit) |
| **RE1 / Framework `win32`** | XAudio2 2.9 em CoreAudio | passes de 10 ms a 48 kHz; source/submix/master com sends, callbacks, loops, ratio/resampling linear, matriz de canais, ADPCM; **efeitos (CreateAudioReverb & co.) aceitos e pass-through** | 3,5 |
| **source-recomp** | SDL/OpenAL | sem DSP no host; DSP do Source roda no guest; lições de sample rate e gate | 3 |
| **macMirror** | OpenAL + EFX parcial | low-pass direto, aux sends aceitos mas não renderizados (“no EAX”) | 2 |
| **Nosso** | AVAudioEngine | PCM, volume, pan, resample | 2 |

O `SwARc` é MIT e o código está em `src/runtime/audio/` (eax.cpp 619, reverb.cpp
530, mixer.cpp 873, source.cpp 439, miles65, digital_reverb) + `hle/dsound.cpp` 1.006.
É o doador óbvio para DirectSound/3D/EAX. Para **XAudio2**, o `xaudio2_9.c` do
framework `win32` (RE1, 30 KB, MIT) é mais completo que o nosso shim em grafo de
submix/sends/ADPCM — mas também **não aplica efeitos**; se o Skyrim depender de reverb
built-in, nenhum dos dois resolve.

### 8.5 Plano mínimo de áudio

**P0 — 3D de verdade (1–2 semanas, vale nos dois cenários).** Posição do listener e do
buffer, min/max distance, rolloff, cone, pan por ângulo, atenuação por distância,
`CommitDeferredSettings`, getters coerentes. É o que corrige o “colado no ouvido” e o
que o `SwARc` já tem prato-feito (DS3D: `hle/dsound.cpp`, `audio/source.cpp`).

**P1a — se o trace mostrar DSFX.** Implementar o plumbing (`SetFX`,
`AcquireResources`, `GetObjectInPath`, `DSEFFECTDESC`, parâmetros por efeito) e os dois
efeitos que o jogo usa: **ParamEq** (biquad peaking) e **Distortion** (waveshaper +
`fGain`/`fEdge`/`fPreLowpassCutoff`/`fPostEQ*`). Custo 1–2 semanas; não há doador pronto
(o Wine não implementa DSFX e o `SwARc` também não), mas as fórmulas/parâmetros
estão na documentação da Microsoft e o nosso mixer já processa PCM por voz. Validar com
ruído/impulso sintético e com o A/B do intercom.

**P1b — se o trace mostrar DSP interno.** Não implementar filtro no host. Investigar
por que o caminho não roda: capability reportada, condição de 3D, INI lido, ou tradução
do próprio DSP. O A/B de INI (item 3 de §8.3) separa “não roda” de “roda fraco”.

**P2 — ambiente (2–4 semanas).** EAX 1–3 + reverb FDN com IRs, se
`bEnableEnviroEffectsOnPC=1` ou se quisermos paridade com o Windows. Aqui o
`SwARc` (MIT) é o doador: `audio/eax.cpp` (619), `reverb.cpp` (530),
`mixer.cpp` (873), `miles65.cpp`; IRs medidos em `tools/eax_capture/`.

**P3 — Skyrim.** `SetEffectChain`/`EnableEffect`/reverb do XAudio2 hoje são no-op. Se o
Skyrim depende de reverb built-in em algum lugar, é o mesmo tipo de trabalho (cadeia de
efeitos por voice), mas o formato é XAudio2, não DSFX.

**Sempre:** testes A/B com buffers sintéticos (o `tests/audio_shims_test.c` já tem a
infra de COM/stdout) e um fixture de voz 3D.

## 9. Dificuldades de trazer elementos de outros projetos

### 9.1 Licenças

| Projeto | Licença | Compatível com o nosso GPLv3? |
|---|---|---|
| `source-recomp` | GPLv3 | Sim (mesma família) |
| `SwARc`, `darksouls-mac` | MIT | Sim |
| Recomp-Framework, DOOM, Wolfenstein, RE1 | MIT | Sim |
| `mtld3d` | zlib | Sim |
| `dxbc-spirv` / SPIRV-Cross | MIT / Apache-2.0 | Sim |
| `macIV` | **sem LICENSE** no repo; kit com MIT (x86recomp) + GPL-3.0 (liberty-pro-max) | Ambíguo; usar os upstreams, não o kit |
| `macVC` | **sem fonte**, binário | Não |
| `macMirror` | `LICENSE.md` é notices; declara base RunnerRecompiled MIT, mas não licencia as adições | Provavelmente MIT, mas pedir confirmação |

Regra prática: **beber do upstream** (`SwARc`, `dxbc-spirv`, `mtld3d`,
`RunnerRecompiled`) e não de kits/binários de terceiros.

### 9.2 ABI e modelo de runtime

- **32-bit Windows vs 32-bit Linux.** O `source-recomp` tem o mesmo *tamanho* de
  ponteiro, mas ABI de chamada (cdecl vs stdcall), loader (ELF vs PE), libc (glibc vs
  MSVC CRT) e exceções (nenhuma vs SEH) diferentes. O bridge D3D9 deles é adaptável;
  o resto não.
- **COM.** Objetos guest de 32 bits com vtable de 32 bits não podem ser passados
  diretamente a objetos host de 64 bits; é preciso proxy/thunk (o `source-recomp` faz
  isso muito bem).
- **Memória de `Lock`.** Qualquer backend “host-side” precisa de um `alloc_app` (ou
  equivalente) para devolver memória no espaço guest. O nosso modelo atual (recursos na
  memória guest) evita isso, mas limita o backend.
- **SEH/TEB.** Só o `SwARc` tem implementação completa; importar é acoplar ao `Ctx`.

### 9.3 Acoplamento e manutenção

- O `Recomp-Framework` nasceu 64-bit (DOOM/Wolf), mas o alvo 32-bit e o backend
  `mtl_render` estão **no main e em uso** pelo RE1; a PR #12 (28/11) é uma variante
  UE3/Blacklight, não a base do win32.
- O `mtld3d` nativo tem dois branches: `feat/native-host` (pin do `source-recomp`, 46
  atrás do main) e `feat/native-d3d` (head da PR #1276, atual, mas sem `Lock` 32-bit e
  recusando fullscreen no host). A PR segue aberta.
- `macIV` e `macMirror` têm bus factor 1 e histórico curto; o `macMirror` não tem CI.
- O `source-recomp` é o mais “produto” (release v0.4.0, installer, CI, docs), mas é
  Source/Linux.

### 9.4 Testabilidade

O nosso maior débito não é feature, é **prova**: não temos oráculo por instrução nem
censo de formas. Antes de trocar qualquer backend, vale investir 2–3 semanas em:
(a) `--compile-forms` + execução de uma amostra de cada forma; (b) oráculo x87/SSE no
estilo `SwARc`; (c) A/B de renderer com captura de frame e hash. Sem isso, qualquer
swap vira “funciona na minha cena”.

### 9.5 Dificuldades específicas do RE1

- **`@call` patches são endereços do executável.** Como os nossos `symbols/`, eles valem
  para uma build/hash específica; trazer o padrão exige reencontrar os call sites por
  análise (o `tools/d3d9calls.py`/`xref.py` do repo ajuda).
- **Packet replay é do MT Framework.** `rn_draw.c` lê estruturas do `sRender` do RE1
  (`SRENDER 0xd5a048`, offsets de alvo/viewport/scissor). Para Gamebryo seria outro
  estudo de RE, sem garantia de ganho — o nosso D3D9 já cobre o caminho.
- **`sm3msl` é o item realmente portável.** É MIT, roda em build time, tem binding fixo
  e foi exercitado em 3.152 shaders SM3. Trazê-lo significa adaptar o binding model ao
  nosso `D3DState`/pipelines (M–L) e resolver constant buffers/vertex layouts.
- **Shadow mode é barato e valioso.** Exige um segundo caminho funcionando (temos D3D9 e
  Metal) e um discriminador de frame; é a melhor forma de comparar antes/depois de
  qualquer mudança de backend.

---

## 10. Recomendações priorizadas

**P0 — antes de qualquer swap (1–3 semanas)**

1. Trace de áudio (SetFX/DS3D/XAudio2) + A/B de INI na cena do intercom; decidir
   entre DSFX, DSP interno e 3D ausente com dado, não com hipótese.
2. Censo de formas + oráculo por instrução (source-recomp/SwARc) para saber o que o
   `emit.py` realmente cobre hoje.
3. Harness de A/B de renderer: `FNV_RENDERER=...`, cenas salvas, captura de frame,
   fps/1% low, e um relatório por jogo. O **shadow mode** do RE1 (dois caminhos
   renderizando o mesmo frame, um deles em janela separada) é o padrão a imitar.

**P1 — ganhos de médio prazo**

4. Áudio 3D (atenuação/pan/cone) no mixer + getters coerentes. Se o trace mostrar DSFX,
   ParamEq/Distortion; senão, só 3D. (S–M)
5. Iniciar as fases F0–F1 do plano (§12): histograma de métodos D3D9 por jogo, harness
   de A/B, build do mtld3d `feat/native-d3d` + patch de host services e
   `FNV_RENDERER=mtld3d` com clear/present. Começar por FO3/FNV. (L)
6. Se os bugs gráficos restantes forem de shader, trocar `sm2msl` por um conversor em
   **build time** no estilo do `sm3msl` do RE1 (`dxbc-spirv` + SPIRV-Cross, com tabela
   por hash de bytecode): 3.152 shaders SM3 já passaram por esse caminho, e ele elimina
   a tradução em runtime. (M–L)

**P2 — se e quando doer**

7. x87 exato (SoftFloat) e SEH, se aparecerem bugs de precisão/mod compatíveis.
8. EAX/reverb completo (IRs) se quisermos paridade de ambiente com o Windows.
9. Manifest `replace`/`hook`/`@call` no emissor para fixes de jogo sem editar C gerado (o RE1 usa `@call` em 99 call sites).
10. EFLAGS empacotado, `musttail`, loads de spin-loop — performance.

---

## 11. Apêndice: evidências principais

**Nosso**

- `tools/translate/emit.py` (843), `tools/translate/flaglive.py` (150),
  `upstream/recomp/rt.h` (modelo de valor, `RT_MEM_BASE`, x87),
  `upstream/recomp/host/d3d9.c` (1.347), `d3d9_metal.m` (2.144), `sm2msl.c` (715),
  `dsound.c` (264), `xaudio2.c` (1.025), `macos/FNVAudioMixer.c` (87),
  `macos/FNVXAudioMixer.c` (400).
- `symbols/*/functions.tsv` (86.069 / 83.029 / 78.498 / 44.597).
- `upstream/LICENSE` (MIT, thetheoryofR); README do
  `thetheoryofR/Fallout-NV-MacOS` (Ghidra → P-code → `emit.py`).
- `docs/SESSION-REPORT-2026-11-26-water-grid-lines.md` (bug de half-pixel, correção no
  backend).

**source-recomp**

- `docs/d3d9-bridge.md`; `setup.sh:110-113` (`MTLD3D_URL/REV`);
  `runtime/d3d9/d3d9metal.h`; `runtime/d3d9.c:136-175` (`alloc_app`);
  `tools/gen_d3d9.py` (649); `runtime/d3d9_generated.c` (2.085);
  `STATUS.md` (números de funções/build).

**mtld3d**

- `docs/STATUS.md` (cobertura/limites), `docs/GAMES.md` (26 jogos, FO3/FNV/Oblivion),
  `windows/core/src/app_profile.rs:60-200` (perfis), `windows/core/src/dxso/` (≈20k,
  330 testes), `unix/` (87k), `windows/` (273k), 4.496 `#[test]`.
- Fork: `kanapitsas/mtld3d` `feat/native-host` @ `101f37d` (+14 commits,
  `native/include/d3d9metal.h`).
- Upstream: issue [#1193](https://github.com/athei/mtld3d/issues/1193),
  PR [#1276](https://github.com/athei/mtld3d/pull/1276) (aberta, +5.179/−2.604),
  issue [#1248](https://github.com/athei/mtld3d/issues/1248) (Lock memory, aberta).

**SwARc**

- `src/runtime/audio/` (eax 619, reverb 530, mixer 873, source 439, miles65,
  digital_reverb), `src/runtime/hle/dsound.cpp` (1.006),
  `src/runtime/hle/d3d9*.cpp`, `src/runtime/hlsl/` (≈7k), `tools/eax_capture/`
  (IRs medidos), `docs/eax.md`, `docs/miles.md`, `LICENSE` (MIT).

**Outros**

- `DOOM-Recomp`/`Wolfenstein-TNO-Recomp`: `.gitmodules` (Recomp-Framework),
  `scripts/build.sh`, `docs/NOTES.md`; framework `tools/recomp64.py` (1.605),
  `win32/tools/recomp_w32.py` (1.400), `runtime/xreverb.c` (184),
  PR [#12](https://github.com/NightSightProductions/Recomp-Framework/pull/12).
- `macMirror`: `tools/lift.py` (1.571), `src/d3d9_metal/` (13.040),
  `third_party/dxbc-spirv`, `third_party/spirv-cross`, `LICENSE.md`.
- `macIV`: README (créditos x86recomp + liberty-pro-max), kit em
  `macIV.app/Contents/Resources/kit` (`bin/recomp_lift`, `recipe.json`, 309 TUs,
  `audio/eax.*`, `hle/dsound.cpp`), `manifest/gtaiv.manifest`.
- `macVC`: README (“download only”), zip com reVC/ANGLE.
- `RE1-Remake-Recomp`: `README.md` (32k funções, 3.152 shaders, shadow mode),
  `patches.txt` (99 `@call`), `src/render/` (1.268 linhas), `tools/unwrap_steamstub32.py`;
  framework pin `4a99133` (`win32/runtime/mtl_render.m` 106 KB, `d3d9_bridge.cpp` 33 KB,
  `sm3msl.cpp` 12 KB, `xaudio2_9.c` 30 KB, `recomp_w32.py` 88 KB).

### 11.1 Referências externas

- mtld3d — issue guarda-chuva do host nativo:
  [athei/mtld3d#1193](https://github.com/athei/mtld3d/issues/1193)
- mtld3d — PR “Build d3d9 as a native macOS library”:
  [athei/mtld3d#1276](https://github.com/athei/mtld3d/pull/1276)
- mtld3d — memória de `Lock` para hosts nativos:
  [athei/mtld3d#1248](https://github.com/athei/mtld3d/issues/1248)
- mtld3d — jogos testados: [docs/GAMES.md](https://github.com/athei/mtld3d/blob/main/docs/GAMES.md)
- source-recomp — [kanapitsas/source-recomp](https://github.com/kanapitsas/source-recomp)
  (bridge: `docs/d3d9-bridge.md`; pin: `setup.sh`)
- origem da nossa pipeline — [thetheoryofR/Fallout-NV-MacOS](https://github.com/thetheoryofR/Fallout-NV-MacOS)
- Recomp-Framework, PR de D3D9→Metal para win32 (variante UE3):
  [NightSightProductions/Recomp-Framework#12](https://github.com/NightSightProductions/Recomp-Framework/pull/12)
- RE1-Remake-Recomp:
  [NightSightProductions/RE1-Remake-Recomp](https://github.com/NightSightProductions/RE1-Remake-Recomp)
- SwARc — [JTM-rootstorm/SwARc](https://github.com/JTM-rootstorm/SwARc)
- liberty-pro-max (Metal do GTA IV, GPL-3.0):
  [Awis13/liberty-pro-max](https://github.com/Awis13/liberty-pro-max)
- Filtro de voz do Fallout 3/NV — `fFilterdBAttenuation`:
  [Fallout.ini (fallout.wiki)](https://fallout.wiki/wiki/Fallout.ini)
- Filtro de voz — relatos e “Modulates Voice”:
  [Power Helmet NPC Speech Volume (Nexus)](https://forums.nexusmods.com/topic/84807-power-helmet-npc-speech-volume-decreased/) ·
  [La Confrérie des Traducteurs](https://www.confrerie-des-traducteurs.fr/forum/viewtopic.php?t=35157) ·
  [PCGamingWiki — Fallout 3](https://www.pcgamingwiki.com/wiki/Fallout_3)
- “Audio distortion” de intercoms/holotapes:
  [Tale of Two Wastelands](https://taleoftwowastelands.com/viewtopic.php?t=3013) ·
  [lStewieAl's Tweaks](https://www.nexusmods.com/newvegas/mods/66347)

---

## 12. Plano de adoção do mtld3d

Objetivo: **mtld3d opcional por flag → padrão por jogo → migração completa**, mantendo o
nosso backend como `legacy` (fallback e features que o mtld3d não tem). A regra é não
quebrar nenhum dos 4 jogos em nenhum passo.

### 12.1 Arquitetura alvo

```
jogo (x86 traduzido)
  └─ d3d9.dll!Direct3DCreate9 / Direct3DCreate9Ex   ← seletor (FNV_RENDERER)
       ├─ LEGACY  : d3d9.c (atual) → d3d9_metal.m + sm2msl + present custom
       └─ MTLD3D  : d3d9_bridge (proxy COM guest) → mtld3d (arm64, D3D9→Metal)
```

- **Fronteira:** o jogo continua vendo objetos COM de 32 bits; o bridge transforma cada
  chamada em uma chamada ao objeto host do mtld3d (ABI arm64). É o mesmo desenho do
  `source-recomp`, mas com o nosso guest (PE/stdcall) e o nosso layer.
- **Seletor:** `FNV_RENDERER=legacy|mtld3d` (default `legacy` até o gate do jogo passar).
  `Direct3DCreate9`/`Ex` escolhem a implementação; o resto do jogo não sabe.
- **Host services:** `d3d9metal_init` com `metal_layer` → nosso `screenLayer`
  (`fnv_surface`), `alloc_app` (fase 2) ou staging (fase 1), `blocking_begin/end`,
  `vendor_id/device_id`, `modes`, `cache_dir`. Sem `NSView` próprio: o mtld3d desenha
  no nosso `CAMetalLayer`.
- **Threads:** criar o device com `D3DCREATE_MULTITHREADED` **ou** serializar as chamadas
  no bridge (o mtld3d suporta os dois; o nosso `d3d9.c` já usa um lock global). Medir.
- **Perfis/vendor:** o mtld3d não vê o PE (host nativo), então os `app_profile` não
  disparam sozinhos. Passar `MTLD3D_CONFIG` (`adapter.spoof=nvidia`, caps) e
  `vendor_id=0x10de` pelo host; manter o nosso spoof de FO3/FNV/Oblivion.
- **Memória:** `MTLD3D_CONFIG` com `memory.pageboxPoolCapMB=64;
  memory.vbibRetentionCapMB=192; memory.vramBudgetMB=1024` (como o `source-recomp`),
  porque o nosso guest de 32 bits divide ~1–1,5 GiB com o jogo.
- **Cache:** `~/Library/Caches/fnv-macos/mtld3d/<jogo>/<versão>/`, limpo quando a versão
  do mtld3d ou o hash do exe mudar.

### 12.2 De onde trazer cada peça (e o que **não** trazer)

| Peça | Origem | Licença | O que usar | Custo |
|---|---|---|---|---|
| Renderer D3D9 | mtld3d **`feat/native-d3d`** (head da PR #1276; 4 à frente do main, 0 atrás) | zlib | D3D9 completo, shaders, formatos, Ex, cache | pin |
| Host services (`metal_layer`, `alloc_app`, `blocking`) | fork **`feat/native-host`** (`native/`) | zlib | patch pequeno a rebasear no `feat/native-d3d` | 1–2 sem |
| **Present hook** (LSFG/SMAA/FXAA/gravação) | patch nosso no mtld3d (ou upstream) | zlib | callback com a textura final antes do `Present`; nossas features ficam no nosso repo | 1–2 sem + upstream |
| Bridge guest→host | Recomp-Framework **`com32.c/h` + `d3d9_bridge.cpp`** (568 linhas + 131) | MIT | stdcall/PE, proxies, staging de `Lock`, tabela de assinaturas, WSI | 2–3 sem |
| Assinaturas/estruturas/semântica | `source-recomp`: `tools/gen_d3d9.py` (`SIGNATURES`), `runtime/d3d9_bridge.h`, `runtime/d3d9.c` | GPLv3 | lista completa de 21 interfaces/226 métodos, traduções i386→arm64, D3D9Ex, gamma, event query, vendor/caps | referência (0,5–1 sem) |
| Tabela de vtables/nargs | nosso `gen/d3d9_methods.h` + `com.c` | nossa | ordem/nargs/stdcall já batem com o d3d9.h | 0 |
| Áudio DSound/3D | SwARc `src/runtime/audio/` + `hle/dsound.cpp` | MIT | DS3D, EAX via Miles, FDN, mixer | M–L (depois) |
| Áudio XAudio2 (Skyrim) | Framework `win32/runtime/xaudio2_9.c` | MIT | vozes/submix/sends/ADPCM | M (depois) |

**Dependências de build do bridge:** headers `windows.h`/`d3d9.h` (os do DXVK native
ou do Wine), um TU C++ (o `build.py` hoje lista fontes C/ObjC explicitamente; é preciso
compilar `.cpp` com `clang++`) e o `com32` (131 linhas) adaptado ao nosso `com.c`/`rt.h`.
Custo **S–M**; não muda o runtime do jogo, só o build.

**Não trazer:**
- O `runtime/d3d9.c` do `source-recomp` inteiro: ele assume Linux ELF, cdecl, gate
  global e o `rt_*` deles. O custo de adaptação é maior que o do bridge do framework.
- O lado PE/Wine do mtld3d: não usamos `d3d9.dll` de Wine.
- O pin `feat/native-host` **como base**: ele está 46 commits atrás do main; serve para
  extrair o patch de host services, não para produção.
- `macIV`/`macVC`.

### 12.3 Fases

**F0 — descoberta e harness (1–2 semanas).**
- Histograma de métodos D3D9 por jogo (instrumentar o `d3d9.c` atual ou `RT_COM_CALLSITES`
  do `com32`): saber exatamente o que FO3/FNV/Skyrim/Oblivion chamam.
- Cenas de A/B salvas + captura de frame + fps/1% low; definir os gates (12.4).
- Congelar o contrato `d3d9_backend`/seletor; decidir staging × `alloc_app` com uma
  medição de locks (texturas dinâmicas).
- **Saída:** relatório de cobertura de métodos e baseline de performance.

**F1 — base mtld3d + host layer (1–2 semanas).**
- Submodule `third_party/mtld3d` pinado no `feat/native-d3d` (ou tag) + série
  `patches/mtld3d/`; build para arm64; testes nativos do mtld3d.
- Patch `0001-native-host` (rebase do `native/`): `metal_layer` no nosso `screenLayer`,
  `blocking_begin/end`, `alloc_app`, `vendor/device`, `modes`, `cache_dir`.
- `FNV_RENDERER=mtld3d` + `Direct3DCreate9` mínimo + clear/present num app de teste.
- CI que compila o mtld3d pinado e o nosso backend no mesmo commit.
- **Saída:** janela preta/clear via mtld3d no nosso layer, sem regressão no legacy.

**F2 — bridge MVP (3–5 semanas).**
- Portar `com32` (1–2 dias) e o `d3d9_bridge.cpp` (2–3 semanas) para o nosso runtime:
  loader do mtld3d, proxies, `D3DPRESENT_PARAMETERS`, `Lock` staging, fábrica
  `Direct3DCreate9/Ex`.
- Traduções que faltam: `D3DADAPTER_IDENTIFIER9`, `D3DLOCKED_RECT/BOX`,
  `D3DDEVICE_CREATION_PARAMETERS`, `LockBox` de volume (o framework devolve
  `INVALIDCALL`; o source-recomp tem).
- D3D9Ex (`Direct3DCreate9Ex`, `IDirect3D9Ex/Device9Ex/SwapChain9Ex`).
- **Saída:** FO3 chega ao menu e cria device; log de métodos não implementados.

**F3 — bring-up FO3/FNV (3–5 semanas).**
- Gameplay, shaders, queries (oclusão/event), state blocks, gamma, resolução/alt-tab,
  MSAA, save/load.
- A/B de frames contra o legacy; corrigir diferenças; medir locks/staging.
- Gate de FO3/FNV; fallback automático para legacy se o device falhar.
- **Saída:** `FNV_RENDERER=mtld3d` joga FO3/FNV por 30 min sem crash e com fps ≥ legacy−5%.

**F4 — Skyrim/Oblivion (3–4 semanas).**
- Skyrim: XAudio2 não muda (áudio é ortogonal), mas D3D9Ex/modos, RESZ/INTZ, neve/água.
- Oblivion: investigar o **hang após load** que o mtld3d documenta; se não resolver,
  Oblivion fica em legacy (e o mtld3d só para os outros).
- Mods/ENB/D3D9Ex: testar os mais comuns.
- **Saída:** matriz por jogo (mtld3d default/opcional/legacy).

**F5 — default e legado (1–2 semanas).**
- Promover mtld3d a default nos jogos que passaram; manter `FNV_RENDERER=legacy`.
- Documentar features que só existem no legacy (12.5); installer/launcher escolhe.
- **Saída:** release com os dois caminhos, sem regressão de save/config.

**Total:** 12–20 semanas; MVP FO3/FNV em **8–12 semanas**. O número anterior de 6–10
semanas era otimista porque não contava a adaptação do bridge nem o bring-up de shaders.

### 12.4 Gates por jogo

Um jogo só vira default quando **todos** passam:

1. Boot → menu → load de save → 30 min de gameplay sem crash.
2. Nenhum método D3D9 não implementado no log; nenhum shader falho.
3. A/B de 20 frames: diferença visual abaixo do limiar acordado (ou explicada).
4. fps médio e 1% low ≥ legacy − 5%.
5. Gamma/brilho, resolução, alt-tab, fullscreen, MSAA, VSync.
6. Save/load e configs intactos (mesmo formato).
7. Sem regressão de áudio/input (áudio é independente).

### 12.5 Features: mtld3d × nosso backend

| Feature | mtld3d | Nosso | Decisão |
|---|---|---|---|
| D3D9 core / formatos / SM1–3 / FFP | completo (26 jogos) | parcial | mtld3d |
| D3D9Ex | sim | não | mtld3d |
| Multithread device | sim | lock | mtld3d |
| MSAA 2/4/8 | sim | sim (4×) | empate |
| Gamma | só fullscreen | no-op | gap nos dois; patch/display ramp |
| MetalFX Spatial | sim | sim | mtld3d |
| LSFG frame generation | **não** | sim | **legacy** (ou fork hook) |
| SMAA/FXAA | **não** | sim | **legacy** (ou fork hook) |
| Gravação (`FNV_RECORD`) | **não** | sim | **legacy** (ou ScreenCaptureKit) |
| Limite de FPS | sim (`present.maxFps`) | sim | mtld3d |
| HDR | sim | não | mtld3d |
| Shader cache em disco | sim | Metal cache | mtld3d |
| Steam Overlay | depende do layer | sim | testar; risco |
| Perfis FO3/FNV/Oblivion | sim (PE) | sim (código) | config explícita |

Consequência: **não dá para “migrar tudo” e manter LSFG/SMAA/gravação sem um hook no
mtld3d.** O caminho recomendado é um **present hook** pequeno (callback com a textura
final + controle do present): assim as features vivem no **nosso** repo, não como patch
de produto dentro do mtld3d. O legacy continua como fallback para quem não usar o hook.

> **Atualização 2026-12-01:** esta tabela está **superada**. O present hook foi
> implementado (patch `0003` em `patches/mtld3d/`) e roda SMAA/FXAA, MetalFX Spatial,
> CAS, LSFG 3.1 e `FNV_RECORD` **também no mtld3d** — essas features não são mais
> exclusivas do `legacy`. A matriz atualizada está na §14.2.

### 12.6 Riscos e mitigação

| Risco | Impacto | Mitigação |
|---|---|---|
| Staging de `Lock` custa caro (streaming de textura) | fps/load | medir em F0; `alloc_app`/`#1248`; cache de staging |
| Oblivion hang (documentado no mtld3d) | 1 jogo | investigar cedo; manter legacy para Oblivion |
| Perda de LSFG/SMAA/gravação | features | legacy default; fork hook só se houver demanda |
| Gamma windowed | brilho | patch no bridge/display ramp; não bloquear |
| Perfis não disparam (sem PE) | FO3 lighting/FNV crash | `MTLD3D_CONFIG` + vendor no host; testes |
| PR #1276 não mergeia | manutenção | pin `feat/native-d3d` + patch pequeno; rebase mensal |
| `feat/native-host` velho (46 atrás) | bugs já corrigidos | usar só como fonte do patch, nunca como base |
| Device multithread | corrupção | `D3DCREATE_MULTITHREADED` ou lock no bridge |
| Espaço de 32 bits | OOM | caps de memória; `alloc_app` page allocator |
| Cache de shader antigo | artefatos | versionar cache por commit/jogo |
| Mods/ENB/D3D9Ex | crashes | matriz de testes; D3D9Ex desde F2 |
| Fork duro com features no presenter | conflito a cada bump | present hook pequeno + upstream; patch series |
| Rust/Cargo no installer | UX | prebuilt `libd3d9.dylib` + SHA/manifest; Rust só para dev |

### 12.7 Áudio: o que fazer com o SwARc

**Não é pré-requisito da migração gráfica** e não deve ser acoplado a ela. O SwARc
(MIT, C++) tem DirectSound 8 + DS3D + EAX 1–3 (via Miles) + reverb FDN + mixer, mas:

- **não tem DSFX** (o caminho provável do filtro do intercom, se o trace confirmar) —
  ninguém tem; teria de ser implementado (ParamEq/Distortion, 1–2 semanas);
- **não tem XAudio2** (Skyrim) — para isso o doador é o `xaudio2_9.c` do framework;
- é C++ acoplado ao `Mixer`/`Voice`/SDL3 deles; portar para o nosso mixer/AVAudioEngine
  é **M–L** (3–6 semanas), ou trocar para SDL3 áudio (L).

Sequência recomendada:
1. **Trace do intercom** (F0): decidir DSFX × DSP interno × 3D ausente.
2. **DS3D mínimo** no nosso mixer (atenuação/pan/cone) — 1–2 semanas, vale nos dois
   cenários e melhora “NPC colado no ouvido”.
3. Se quisermos ambiente/EAX: portar `eax.cpp`/`reverb.cpp` (M) — não o stack inteiro.
4. Se DSFX: implementar ParamEq/Distortion (1–2 semanas).
5. Skyrim: portar `xaudio2_9.c` do framework (M) se o reverb built-in for necessário.

**Veredito:** trazer o áudio do SwARc inteiro agora é caro e não resolve o bug relatado;
o melhor custo-benefício é DS3D mínimo no nosso mixer + o trace, e só depois EAX/DSFX.

### 12.8 Resposta curta: qual caminho economiza mais trabalho?

> **Correção após validação técnica e implementação (29/11/2026):**
> A recomendação original abaixo superestimava o esforço (12–20 semanas) por propor duas
> dependências desnecessárias:
> 1. **Não é preciso rebasear `feat/native-host` (`native/` + `d3d9metal.h`)**: a PR #1276
>    (`athei/mtld3d`, branch `feat/native-d3d`) já compila `libd3d9.dylib` nativo arm64
>    exportando `_Direct3DCreate9` e `_Direct3DCreate9Ex` e aceitando `NSView*` diretamente
>    em `hDeviceWindow`/`hFocusWindow` (exposto via `fnv_host_view()` em `macos/FNVApp.m`).
>    Os únicos 2 patches necessários no `mtld3d` são mínimos e cirúrgicos:
>    - `0001-config-add-shaderCache.dir` (relocar cache de shaders para fora do `.app`);
>    - `0002-metal-guard-setMathMode` (guarda `respondsToSelector:` para macOS 14 Sonoma).
> 2. **Não é preciso portar C++ (`com32` + `d3d9_bridge.cpp`) do Recomp-Framework**: uma
>    ponte pura em C (`upstream/recomp/host/d3d9_mtld3d.c`) sobre o nosso `com.h`/`gheap.c`
>    já existente resolve `dlopen`, identidade COM, marshaling 32↔64-bit (`GetAdapterIdentifier`
>    1104B→1100B, `D3DPRESENT_PARAMETERS` 56B↔64B com `Windowed=TRUE`, `GetCreationParameters`
>    24B→16B, ABI `float` ARM64), staging transiente em memória guest para `Lock`/`LockRect`/
>    `LockBox` e os 5 helpers do `d3dx9.c`, sem introduzir C++ no host e sem quebrar nenhum
>    teste C standalone (via stubs `__attribute__((weak))` em `d3d9.c`).
>
> O detalhamento completo do que já foi entregue nas Etapas 1 e 2 está em
> [HANDOFF-MTLD3D-BACKEND-2026-11-29.md](HANDOFF-MTLD3D-BACKEND-2026-11-29.md).

**Não existe “branch do merge”.** A PR #1276 está **aberta** (não mergeada). O branch
dela é o `feat/native-d3d` (main + 4 commits, atual); o `feat/native-host` é o pin
**antigo** do `source-recomp` (46 commits atrás) e **não precisa ser usado** — `feat/native-d3d`
com os 2 patches em `patches/mtld3d/` substitui-o completamente.

**Caminho efetivamente adotado:**

1. **Base `mtld3d` `feat/native-d3d` + 2 patches mínimos** em `patches/mtld3d/` (`shaderCache.dir`
   e guarda `setMathMode` para macOS 14 Sonoma), empacotado como `Contents/Frameworks/libmtld3d.dylib`
   via `--mtld3d-dylib` no `tools/build.py`.
2. **Ponte pura em C (`d3d9_mtld3d.c`)** sobre o nosso `com.h`/`gheap.c`, opt-in via
   `FNV_RENDERER=mtld3d`, mantendo `legacy` como padrão.
3. **Present hook** (`LSFG`/`SMAA`/`FXAA`/`FNV_RECORD`) adiado para a Etapa 4, somente após
   validação em jogo real (Etapa 3).
4. **SwARc áudio** mantido ortogonal e separado da migração gráfica.

### 12.9 Fork, pin ou upstream? (a pergunta central)

**Recomendação: fork com delta pequeno (ou submodule + patch series, se a
reprodutibilidade for prioridade) + pin por release. Não um fork duro com features,
nem uma cópia congelada.**

O que eu faria:

1. **Fork de desenvolvimento** (`nosso/mtld3d`) com o delta em **poucos commits
   independentes** sobre `feat/native-d3d` (ou `main` depois do merge). Para release,
   **pin** do commit/tag; se preferir auditoria, o mesmo delta vira
   `third_party/mtld3d` (submodule) + `patches/mtld3d/`.
2. **Delta mínimo e ordenado** (seja em commits do fork ou em patches):
   - `0001-native-host.patch` — `metal_layer`/`alloc_app`/`blocking`/`modes` (o que o
     `feat/native-host` já tem; rebase no `feat/native-d3d`).
   - `0002-present-hook.patch` — callback antes do present, para LSFG/SMAA/FXAA/gravação.
   - Nada de feature de produto dentro do mtld3d: o hook é genérico; as features ficam
     no nosso repo.
3. **Branch de integração** (`mtld3d/integration`) que aplica o delta sobre o pin; CI
   roda os testes nativos do mtld3d + os nossos gates (A/B, boot, 30 min). No fork, é
   um `git merge upstream/main` mensal; na variante submodule, um rebase da série.
4. **Cadência:** bump mensal para o `main` (ou para o tag mais novo) + **canary**
   semanal não bloqueante; o release do nosso port congela o pin testado.
5. **Upstream primeiro:** mandar o host services e o present hook como PRs ao `athei`.
   Quando entrarem, a série encolhe; quando a #1276 entrar, o `0001` some.
6. **Build:** ou (a) o usuário compila com Rust (mtld3d exige 1.99+), ou (b) embarcamos
   a dylib nativa pré-compilada (`libd3d9.dylib` na PR; `libd3d9metal.dylib` no fork)
   com SHA-256 e `manifest.json` do commit — como o `source-recomp` faz. A opção (b)
   preserva a UX do nosso installer (sem Homebrew/Rust).

**Fork ou submodule+patches?** Os dois são aceitáveis; o que importa é o **tamanho do
delta**. O fork é mais simples para desenvolver e mandar PRs (e é o que o kanapitsas
fez); o submodule+patches é mais reprodutível e auditável, mas exige `rebase` e build
glue. Sugiro **fork para F1–F3** e **pin/tag (ou patch series) para o release**, para
que o instalador tenha um commit imutável.

**Por que não um fork duro com as features dentro?** O mtld3d está muito ativo: ~46
commits desde 30/10, releases v0.15.1 (26/10) → v0.15.5 (17/11), 6 PRs abertas, e o
presenter é justamente a área que mais muda (`presenter.rs`, `present.rs`, frame
latency). Patches de LSFG/SMAA no presenter conflitariam a cada bump. Um hook genérico
é menor, upstreamável e mantém o custo de rebase baixo.

**Por que não uma versão congelada?** Congelar é reprodutível, mas perde correções. O
próprio `source-recomp` é o alerta: o pin `feat/native-host` está **46 commits atrás**
(v0.15.1) e não tem as correções de v0.15.2–v0.15.5. Para um port que está *começando*
no mtld3d e tem 4 jogos para validar, seguir o upstream com pin + rebase é melhor.

**Por que o kanapitsas tem um mtld3d “congelado”?** Não é congelamento de
desenvolvimento; é **pin de reprodutibilidade + fork do host nativo**:
- o fork dele carrega o crate `native/` e o contrato `d3d9metal.h`, que **não existem
  no upstream** (é o que a PR #1276 tenta resolver);
- ele embarca `libd3d9metal` pré-compilado e um `manifest.json` com o commit; rebasar
  invalidaria o binário e exigiria revalidar os jogos;
- a PR é o caminho de saída; até ela entrar, o fork é a única forma de ter o host
  nativo. O custo é ficar 46 commits atrás — aceitável para ele, não ideal para nós.

**Tabela de estratégias:**

| Estratégia | Prós | Contras | Quando usar |
|---|---|---|---|
| Cópia congelada (vendor) | reprodutível, zero surpresa | perde fixes; vira dívida | só branch de release |
| **Pin por tag + patch series** | fixes por release; rebase controlado; auditável | exige CI/rebase mensal | **nosso caso** |
| Rolling `main` | sempre atual | regressões; rebase constante | canary, nunca release |
| Fork duro com features | controle total | dívida alta; conflitos no presenter | só se o upstream recusar o hook |

**Present hook — desenho mínimo.** Uma função exportada pelo nosso patch/upstream:
`mtld3d_set_present_hook(device, fn, user)` chamada antes do primeiro `Present`, com
`fn(user, CAMetalLayer*, MTLTexture*, w, h, frame)`; o host pode pós-processar
(SMAA/FXAA/LSFG), gravar e devolver a textura a presentar (ou presentar ele mesmo).
Isso cobre LSFG, AA e gravação sem tocar no encoder. Se o upstream aceitar, melhor;
se não, é um patch de ~100–200 linhas no presenter, com conflito gerenciável.

## 13. Limitações desta análise

- Não executei nenhum dos ports; notas de “joga/trava” vêm dos READMEs/`GAMES.md` e de
  issues, não de teste próprio.
- Não tive acesso ao `Fallout3.exe` neste checkout; a conclusão sobre o filtro do
  intercom é baseada em INI, dados do GECK e relatos da comunidade, e **precisa** do
  trace descrito em §8.3 para virar certeza.
- LOC e commits são uma foto de 29/11/2026; os projetos estão ativos (o `mtld3d` recebeu
  4 commits entre 24 e 27/11; o `source-recomp`, em 26/11).
- O `darksouls-mac` foi analisado por leitura do README/PLAN/manifest/símbolos; o
  submodule `vendor/x86recomp` não está populado neste checkout, então os detalhes do
  fork (branch `darksouls`) vêm do que o repositório documenta.
- O `RE1-Remake-Recomp` foi analisado no commit `3c53deb` com o framework pinado em
  `4a99133` (o submodule `framework/` não está populado localmente; os arquivos foram
  lidos no GitHub nesse commit).
- `portal2-recomp` foi excluído por ser o mesmo commit/árvore do `source-recomp`
  (`44192e1`); não há análise separada.
- `x86recomp` foi excluído por ser um snapshot ancestral do `SwARc` (0 commits
  próprios); os forks (`aplaino/x86recomp` e o kit do `macIV`) aparecem dentro de
  `darksouls-mac`/`macIV`, não como projeto separado.
- **Atualização 2026-12-01 (§14):** o estado descrito aqui é a foto de 29/11. Desde então
  a migração gráfica foi concluída, o backend padrão passou a ser o `mtld3d` e o áudio
  DSFX/DS3D entrou. As notas de “mtld3d ainda não é default”, “perderíamos
  LSFG/SMAA/gravação” e a estimativa de 12–20 semanas **não valem mais**; ver §14.

---

## 14. Atualização 2026-12-01: a migração para o mtld3d está concluída

**Estado:** concluída. O `mtld3d` é o **backend D3D9 padrão dos quatro jogos**; o nosso
`d3d9.c`/`d3d9_metal.m`/`sm2msl.c` virou o fallback **`legacy`**. As features de
apresentação que motivavam a desconfiança da §12.5 (frame generation, upscaling, AA,
gravação) continuam existindo nos dois caminhos, porque agora vivem no nosso present
hook e não dentro do mtld3d.

Tempo real: **~2 dias** (29–30/11) entre o opt-in e o default, contra a estimativa de
12–20 semanas da §12.3. A diferença não é mérito de execução: é consequência das três
decisões de escopo registradas na §12.8 — usar a PR #1276 como base (sem rebasear
`feat/native-host`), ponte em C pura (sem `com32`/`d3d9_bridge.cpp` em C++) e **present
hook genérico** em vez de features dentro do mtld3d.

### 14.1 O que foi entregue

| Peça | Onde | O que faz |
|---|---|---|
| **Patch series do mtld3d** | `patches/mtld3d/000{1,2,3}-*.patch` | `0001` move o shader cache para fora do `.app` assinado; `0002` guarda `setMathMode:` (macOS 15+) para rodar no piso macOS 14; `0003` exporta `mtld3d_set_present_hook` (fases 0/1, retornos 0–4) e semeia `att.set_screen_pixels()` no `finish_attach` |
| **Build/distribuição** | `.github/workflows/build-mtld3d.yml` | Clona a PR #1276 no commit pinado (`da3caade`), aplica os 3 patches, compila `MACOSX_DEPLOYMENT_TARGET=14.0` em runner `macos-15`, confere os símbolos exportados (`Direct3DCreate9/Ex`, `mtld3d_set_present_hook`) e o `minos 14.0`, e publica `libmtld3d-macos-arm64.dylib` + `.sha256` como asset de release (tag `mtld3d-v0.15.5-p3`); a suíte `test-native-d3d` (53/53) foi rodada no build local registrado no HANDOFF |
| **Ponte guest→host** | `upstream/recomp/host/d3d9_mtld3d.c` | `dlopen` + proxies COM de 32 bits, marshaling de `D3DADAPTER_IDENTIFIER9`/`D3DPRESENT_PARAMETERS`/`D3DDEVICE_CREATION_PARAMETERS`, staging de `Lock`/`LockRect`/`LockBox`, `Windowed=TRUE` com o `NSView` do host |
| **Present hook** | `macos/FNVPostProcess.m` + patch `0003` | SMAA 1x / FXAA → MetalFX Spatial → **CAS** → LSFG 3.1 (2 drawables, espaçamento simétrico via `afterMinimumDuration:`) + **`FNV_RECORD`** (H.264 por hardware); respeita VSync e limite de FPS; fast-path `return 0` quando nada está ativo |
| **MSAA de hardware** | `macos/OptionsFallout.m` + `iMultiSample` | `MSAA 2x / 4x / 8x (Hardware)` no dropdown de AA, visível apenas quando o backend mtld3d está ativo |
| **CAS** | `macos/FNVPostProcess.m`, `upstream/recomp/host/d3d9_metal.m` | FidelityFX CAS em `Off`/`Light`/`Balanced`/`Strong` (`FNV_SHARPNESS=0..3`), depois do upscale e antes do frame generation, nos **dois** backends |
| **Seleção de backend** | `d3d9_mtld3d.c`, `quick-install.sh`, `Options*.m` | `FNV_RENDERER` ausente ou `mtld3d` → mtld3d quando a dylib está no bundle; `FNV_RENDERER=legacy` → fallback; `--no-mtld3d` compila só o legacy; `--mtld3d-dylib` usa um build local |
| **Áudio (ortogonal, §12.7)** | `host/dsound.c`, `macos/FNVAudioMixer.c` | DSFX `ParamEq` + `Distortion` por voz (intercom do Rivet City) e `IDirectSound3DBuffer`/`Listener` com atenuação e pan |

### 14.2 Matriz de features atualizada (§12.5 superada)

| Feature | mtld3d (default) | legacy (fallback) |
|---|---|---|
| D3D9 core / formatos / SM1–3 / FFP | completo | parcial |
| D3D9Ex, device multithread, shader cache em disco, HDR | sim | não (não pedido pelos 4 jogos base) |
| MSAA 2/4/8 | sim (hardware, `iMultiSample`) | sim (4×) |
| MetalFX Spatial / Bilinear | sim (hook) | sim (nativo) |
| SMAA 1x / FXAA | sim (hook) | sim (nativo) |
| CAS sharpening | sim (hook) | sim (nativo) |
| LSFG 3.1 frame generation | sim (hook, 2 drawables) | sim (nativo) |
| Apple Frame Gen 2×/4× (grátis) | sim (hook) | sim (nativo) |
| `FNV_RECORD` (H.264) | sim (hook) | sim (nativo) |
| Limite de FPS / VSync | sim (hook) | sim (nativo) |

Ou seja: **o delta entre os backends deixou de ser “features” e passou a ser correção
D3D9** (formatos, fixed-function, shaders, queries, Ex, HDR). É exatamente o delta que
justificou a migração.

### 14.3 Modelo de distribuição (por que não shipamos a lib no repositório)

O repositório **não versiona binário**. O CI compila e publica o asset de release; o
`quick-install.sh` baixa, confere SHA-256 (arquivo `.sha256` do release), cacheia em
`~/Library/Caches/fnv-macos/mtld3d/<tag>/` e injeta via `tools/build.py
--mtld3d-dylib`, que copia para `Contents/Frameworks/libmtld3d.dylib`, ajusta
`@rpath`/`install_name` e assina ad-hoc. Consequências:

- **O usuário não precisa de Rust/Cargo** (o build do mtld3d exige toolchain Rust
  recente e ~15 min em runner arm64). Esse era o risco de UX listado na §12.6.
- **Reprodutibilidade e auditoria:** o commit pinado e os 3 patches estão no repo; a tag
  do release identifica o binário. Um bump = atualizar `MTLD3D_BASE_COMMIT` + a série de
  patches + a tag (`MTLD3D_RELEASE_TAG`) no workflow e no installer.
- **Fallback gracioso:** se o download falhar, o installer avisa e segue com o legacy; em
  runtime, `d3d9_mtld3d_active()` só ativa se a dylib carregar.
- **Licença:** a dylib continua **Zlib** (compatível com a GPLv3 do port); o código-fonte
  não é derivado no nosso repo, só a série de patches.

### 14.4 Gates por jogo (§12.4) — o que já passou

| Jogo | Estado | Evidência |
|---|---|---|
| **Fallout 3** | **PASS** | menu → Continue/save → gameplay; 2560×1600 nativo sem resampling para 2880×1800; MSAA 2/4/8, SMAA 1x e LSFG 3.1 validados; sanity `LEGACY_BOOT_OK_8S` no fallback ([HANDOFF](HANDOFF-MTLD3D-BACKEND-2026-11-29.md)) |
| **Fallout: New Vegas** | parcial | ponte 32↔64-bit e criação de device cobertas por teste; **A/B visual e gameplay pendentes** |
| **Skyrim** | parcial | build host-check passa; A/B no jogo **pendente** |
| **Oblivion** | parcial | build host-check passa; **não testado em jogo** (o mtld3d documenta um hang após load sob Wine, que precisa ser verificado aqui); A/B **pendente** |

A matriz §12.4 (30 min de gameplay, zero método não implementado, A/B de 20 frames,
fps ≥ legacy−5%, gamma/alt-tab/MSAA/VSync, save/load, áudio/input) **continua sendo o
checklist de release** — o que mudou é que ela agora é usada para promover/segurar cada
jogo individualmente, não para decidir se o backend entra.

### 14.5 Riscos que permanecem

| Risco | Situação | Mitigação |
|---|---|---|
| PR #1276 não mergeada | patches sobre `feat/native-d3d` | delta de 3 patches pequenos; rebase mensal; enviar o hook (`0003`) e os guards (`0001`/`0002`) como PRs ao upstream |
| Bump do mtld3d quebrar o hook | `presenter.rs` é área ativa | hook é genérico e pequeno; CI compila e valida a dylib a cada mudança em `patches/mtld3d/**` |
| Oblivion (hang documentado) | não validado no port | gate §12.4 antes de promover; `FNV_RENDERER=legacy` por jogo |
| Gamma só em fullscreen, mods/ENB/D3D9Ex, Steam Overlay no layer mtld3d | não testados neste ciclo | testes de regressão; legacy continua disponível |
| Dylib ausente (offline, SHA inválido) | cai para legacy | manter o caminho legacy testado no CI (`--no-mtld3d`) e no sanity de boot |

### 14.6 O que muda nas conclusões desta análise

1. **§1/§12.5:** “backend opcional atrás de flag, não substituição” foi superado —
   substituição com fallback, e sem perda de features.
2. **§12.3:** a estimativa de 12–20 semanas não se confirmou (~2 dias). O que era caro
   (rebase do `feat/native-host`, `com32` + `d3d9_bridge.cpp` em C++, reimplementar
   LSFG/SMAA/gravação) simplesmente não foi necessário.
3. **§7.2:** “perderíamos LSFG/MetalFX/SMAA/FXAA/gravação” deixou de ser verdade com o
   present hook; o que se ganhou (cobertura D3D9, D3D9Ex, MSAA de hardware, shader
   cache) veio sem contrapartida de features.
4. **§12.9:** a estratégia adotada foi **pin por commit + patch series + asset de release
   pré-compilado**, com a dylib construída no CI — nem fork duro, nem cópia congelada.
5. **Áudio (§12.7):** o DSFX ParamEq+Distortion e o DS3D mínimo foram implementados no
   nosso mixer, como recomendado, sem trazer o stack do SwARc.

## 15. Atualização 2026-12-04: default global, sem gate por jogo

O estado real em `main` é o mesmo descrito na §14, mas a §12 e a §14.5 ainda dão a
entender que haveria promoção jogo a jogo. Não há: a seleção de backend é **global**.

- `upstream/recomp/host/d3d9_mtld3d.c` — `d3d9_mtld3d_active()` usa mtld3d sempre que a
  dylib carrega (`FNV_RENDERER` ausente ou `mtld3d`); `FNV_RENDERER=legacy` é opt-in.
  Não há condicional por jogo.
- `quick-install.sh` — baixa e embute a dylib por padrão para **qualquer** `--game`;
  `--no-mtld3d` remove o backend nativo do bundle.
- `macos/OptionsFallout.m`, `OptionsSkyrim.m` e `OptionsOblivion.m` — `isMtld3dBackend()`
  é idêntico nos três e só checa `FNV_RENDERER` + existência da dylib.

Consequências para o texto anterior:

1. **§12.1** (“default `legacy` até o gate do jogo passar”) e **§12.8** (“mantendo `legacy`
   como padrão”) estão superadas.
2. **§14.5**, linha “Oblivion (hang documentado) … gate §12.4 antes de promover”: o runtime
   **já promove** mtld3d para Oblivion. O gate da §12.4 continua válido como checklist de
   **validação/qualidade** (§14.4), não como condição para o default.
3. O fallback `legacy` ocorre apenas com `--no-mtld3d`, `FNV_RENDERER=legacy` ou falha no
   download/carregamento da dylib — e nesse caso vale para todos os jogos igualmente.

Em resumo: **default técnico ≠ jogo validado**. Os quatro jogos saem com mtld3d por
padrão; o status de validação em gameplay segue o da §14.4 (Fallout 3 PASS; FNV, Skyrim e
Oblivion pendentes de A/B).

