# Relatório — Semana 7: integração do top-level e RTL v1.0

## 1. Objetivo da semana

Integrar todos os blocos no `minisoc_top`, com as interfaces de topo do Block
Guide (§3), a sequência de reset (§4.2) e as travessias entre os domínios de
clock, e verificar o MiniSoC de ponta a ponta seguindo o modelo de
programação (§9).

**Entregável:** RTL v1.0 (`minisoc_top` e blocos), testbench de ponta a ponta,
análise de CDC e tag `rtl-v1.0` para o verificador parceiro.

**Critério de aceite:** os 14 passos do BG §9 executados com sucesso pelas
interfaces de topo; lint sem erros; travessias de clock sincronizadas ou
justificadas.

## 2. O que foi feito

### 2.1 `minisoc_top` (`rtl/minisoc_top.sv`)

**Interfaces de topo (BG §3):** `clk`, `rst_n`, `spi_sclk`, `spi_cs_n`,
`spi_mosi`, `spi_miso`, `mem_clk`, `mem_i_data[31:0]`, `mem_i_wr_en`,
`mem_i_addr[9:0]` e `mem_o_data[31:0]`, exatamente como no Block Guide.

**Blocos instanciados:** `minisoc_spi` (domínio `clk`), `minisoc_pll_mock`
(gera o `sys_clk`), `minisoc_aes_top` (domínio `sys_clk`) e `minisoc_memory`
(`mem_clk` ou `sys_clk`, conforme o dono).

### 2.2 Sequência de reset

| Domínio | Reset |
|---------|-------|
| `clk` | ativação assíncrona por `rst_n`; liberação sincronizada com 2 FFs |
| `sys_clk` | em reset enquanto o PLL não trava: `sys_run_q`, um FF em `clk`, copia `PLL_LOCKED`; depois do lock, a liberação passa por uma cadeia de 4 FFs em `sys_clk` [Dúvida 14] |
| `spi_sclk` | contadores de bits zerados com `spi_cs_n = 1` (Semana 5) |
| memória | sem reset (BG §3): o conteúdo sobrevive ao `rst_n` |

Desligar o PLL coloca o domínio `sys_clk` em reset de novo.

### 2.3 Travessias de clock (CDC)

| Travessia | Sinal | Técnica |
|-----------|-------|---------|
| `spi_sclk` → `clk` | quadro SPI | toggle (Semana 5) |
| `clk` → `sys_clk` | START | **toggle**: `start_tgl` muda a cada START; 2 FFs em `sys_clk` + 1 FF para detectar a mudança → pulso de 1 ciclo |
| `clk` → `sys_clk` | configuração | quase-estática: capturada pelo engine no START |
| `sys_clk` → `clk` | BUSY, DONE, ERROR | 2 FFs |
| `sys_clk` → `clk` | BLOCKS_DONE (9 bits) | **Gray** + 2 FFs + **filtro de estabilidade** (só atualiza quando duas amostras seguidas coincidem) |
| `mem_clk` × `sys_clk` | memória | sem travessia: o mux escolhe clock, endereço, dado e write-enable de um único lado |

Decisões de projeto:

- **Descarte do START após o reset do `sys_clk`.** A cadeia de sincronização
  do START é zerada pelo reset do `sys_clk`, mas o toggle no domínio `clk`
  pode estar em 1 (número ímpar de STARTs). Ao religar o PLL, a cadeia copiaria
  esse nível e veria uma "mudança" que não é um START. Um contador de 2 bits
  ignora o detector nos 3 primeiros ciclos após o reset.
- **START só com `MEM_SEL_AES = 1` e o PLL travado.** Fora dessas condições o
  START é ignorado [Dúvida 12]: sem a memória, o engine leria e escreveria no
  vazio; sem o PLL, o `sys_clk` está parado.
- **Filtro de estabilidade no BLOCKS_DONE.** O código Gray garante que só um
  bit muda por incremento, mas a volta a 0 no START muda vários bits de uma
  vez. Como BLOCKS_DONE muda no máximo a cada 22 ciclos de `sys_clk`, exigir
  duas amostras iguais nunca perde uma atualização e descarta valores em
  transição.
- **Mux de clock simples na memória.** A troca de dono só ocorre com os dois
  lados ociosos (BG §7.2), ou seja, com `wr_en = 0` dos dois lados: um pulso
  estreito na troca só faria uma leitura, sem alterar o conteúdo. Um mux sem
  glitch exigiria os dois clocks ativos, e o `sys_clk` fica parado com o PLL
  desligado [Dúvida 4].

### 2.4 Testbench `minisoc_top_tb`

O DUT é acessado **apenas pelas interfaces de topo**: mestre SPI a 25 MHz,
`mem_clk` de 200 MHz e `clk` de 2 GHz. Os vetores são os do modelo de
referência da Semana 6.

| Verificação | Detalhe |
|-------------|---------|
| 14 passos do BG §9 | 6 operações completas: ECB cifra (1 bloco, PLL /1), ECB decifra (2, /2), CBC cifra (2, /4), CBC decifra (256, /8), CTR cifra (256, com wrap do contador, /1) e CTR decifra (2, /2); resultado lido pela interface MEMORY DATA e comparado com o modelo |
| Status via SPI | AES_STATUS no fim = DONE, ERROR = 0, BLOCKS_DONE = NUM_BLOCKS; BUSY = 1 durante a operação de 256 blocos |
| Religar o PLL | AES_STATUS = 0 depois do lock (nenhum START espúrio) |
| Configuração inválida | NUM_BLOCKS = 0: ERROR = 1 e DONE = 1 via SPI; memória intacta |
| START ignorado | com `MEM_SEL_AES = 0` e com o PLL desligado (inclusive depois de religá-lo): status e memória inalterados |
| Reset | VERSION, SYS_STATUS, AES_STATUS e SYS_CONTROL no valor inicial; após um segundo `rst_n`, registradores zerados e **memória preservada** |

**Teste de mutação** (8 mutações no `minisoc_top`): o testbench falhou com a
memória sempre do lado do AES, o reset do `sys_clk` ignorando o lock, o START
sem o descarte após o reset, o START sem checar `MEM_SEL_AES`, o START
passado direto (sem toggle), o BLOCKS_DONE sem código Gray e o DONE ligado ao
BUSY. A mutação "START sem checar o lock" é equivalente: com o PLL desligado o
`sys_clk` está em reset, e o descarte após o reset já ignora esse START.

**Observação de simulação:** os contadores de bits do SPI têm reset assíncrono
por `spi_cs_n = 1`, por nível. No hardware o `spi_cs_n` parado em 1 desde o
power-up já os mantém zerados; no simulador o bloco só reage a uma borda, então
o testbench gera uma transição de `spi_cs_n` antes do reset.

### 2.5 Análise de CDC

Alvo `make cdc` (SpyGlass, goals `cdc/cdc_setup_check` e
`cdc/cdc_verify_struct`), com as restrições em `scripts/cdc/`:

- **Clocks:** `clk`, `spi_sclk`, `mem_clk` e `sys_clk` em quatro domínios
  assíncronos; portas de dados no domínio da sua interface (`mem_i_*` em
  `mem_clk`, `spi_mosi`/`spi_cs_n`/`spi_miso` em `spi_sclk`).
- **Resets:** `rst_n`, `spi_cs_n` (ativo em 1) e os resets internos
  sincronizados (`rst_clk_q[1]`, `sys_run_q`, `rst_sys_q[3]`).
- **Dois modos da memória:** o mux de clock da memória recebe `mem_clk` e
  `sys_clk`, mas só um é usado por vez. A análise roda duas vezes, com
  `MEM_SEL_AES` fixado (`set_case_analysis`):
  - `cdc-aes` (`MEM_SEL_AES = 1`): memória em `sys_clk`; `mem_o_data` não é
    lida de fora nesse modo (BG §7.2);
  - `cdc-ext` (`MEM_SEL_AES = 0`): memória em `mem_clk`; o engine fica parado
    (o START não chega a ele), então a configuração e a leitura da memória são
    estáticas para ele (`quasi_static`). Esses caminhos são verificados no modo
    AES, onde o SpyGlass os reconhece como sincronizados pelo START.
- **Quase-estáticos e Gray:** `rd_data_q` do SPI (escrito antes do quadro em
  que é deslocado) declarado `quasi_static`; `bd_gray_q` declarado como Gray.
- **Waiver:** Reset_sync02 no `minisoc_spi` — o reset do lado `spi_sclk` é
  liberado em sincronia com `clk`. Não há como sincronizá-lo com `spi_sclk`,
  que só oscila durante uma transação; o reset é liberado com o barramento
  parado.

**Warnings restantes (justificados):**

| Regra | Onde | Justificativa |
|-------|------|---------------|
| Ac_conv02 | `bd_sync1_q` → `bd_clk_q` | BLOCKS_DONE atravessa em Gray (um bit por incremento) e passa pelo filtro de estabilidade, que cobre a volta a 0 no START |
| Ac_conv04 | `st_sync1_q` (BUSY, DONE, ERROR) | três sinais de nível independentes, cada um com 2 FFs; o software lê o status por SPI, muitos ciclos depois de qualquer mudança |
| Ac_conv04 | `frame_q` → registradores do SPI | o quadro inteiro está estável quando o toggle sinaliza a chegada; os bits não precisam ser sincronizados um a um |
| Clock_check07 | `clk` → `sys_clk` | o `sys_clk` é derivado do `clk` pelo PLL mock e é declarado de propósito como domínio próprio (assíncrono) |
| Reset_sync04 | `st_sync1_q`, `tgl_sync_q` | sincronizadores de dados que usam o reset de `clk`; a ferramenta os interpreta como sincronizadores de reset |

## 3. Resultados

| Etapa | Resultado |
|-------|-----------|
| `minisoc_top_tb` | **PASS** — 2 131 verificações |
| Testbenches anteriores (6) | **PASS** — 514 + 20 + 21 + 84 + 159 + 6 445 verificações |
| Lint `minisoc_top` | 0 fatal, 0 error, 0 warning, 2 infos |
| Lint dos demais módulos (13) | 0 fatal, 0 error, 0 warning, 2 infos em cada |
| CDC, modo AES (`MEM_SEL_AES = 1`) | 0 error; **0 travessias sem sincronização**; 11 warnings justificados (seção 2.5) |
| CDC, modo externo (`MEM_SEL_AES = 0`) | 0 error; **0 travessias sem sincronização**; 5 warnings justificados (seção 2.5) |
| Fluxo completo (`make test`) | `=== Fluxo concluido com sucesso ===` |

Ferramentas: SpyGlass X-2025.06-SP2 e VCS X-2025.06-SP2, em 10/12/2026. Logs
completos em `docs/reports/logs/` (`lint_*`, `compile_*`, `sim_*` e
`cdc_minisoc_top_{aes,ext}.log`).

## 4. Problemas encontrados

- **CDC — primeira execução sem restrições.** `set_option sgdc` não existe
  nesta versão do SpyGlass e o arquivo de restrições foi ignorado (todos os
  clocks e resets "unconstrained"). Corrigido para `read_file -type sgdc`.
- **CDC — mux de clock da memória.** Com os dois clocks propagados pela
  memória, a ferramenta apontou travessias `mem_clk` ↔ `sys_clk` inexistentes
  na prática (Clock_info05, Clock_glitch05, Ac_unsync02). A análise passou a
  rodar com `MEM_SEL_AES` fixado em cada um dos dois valores.
- **CDC — sintaxe.** `cdc_false_path` exige `-from_type`/`-to_type` nesta
  versão; substituído por `quasi_static`, que descreve melhor o caso (engine
  parado no modo externo).
- **Simulação — `spi_cs_n` no instante 0.** Ver a observação da seção 2.4.

- O Block Guide não define o comportamento de START com `MEM_SEL_AES = 0` ou
  sem o PLL travado; adotou-se ignorar [Dúvida 12].
- O número de ciclos de reset do `sys_clk` após o lock não é definido;
  adotaram-se 4 [Dúvida 14].

## 5. Próximos passos (Semana 8)

- SDC com os quatro clocks e os grupos assíncronos.
- PLL mock e memória como caixas-pretas na síntese.
- Síntese do RTL v1.0 e relatório de baseline (área, timing, potência).
