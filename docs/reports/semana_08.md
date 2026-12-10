# Relatório — Semana 8: síntese inicial (baseline)

## 1. Objetivo da semana

Sintetizar o RTL v1.0 (`rtl-v1.0`) com o Design Compiler e registrar o
baseline de área, timing e potência, que será a referência para a síntese
low power da Semana 13.

**Entregável:** SDC com os quatro clocks, script de síntese, netlist e
relatórios de baseline.

**Critério de aceite:** síntese sem erros, com PLL mock e memória como
caixas-pretas; restrições completas (`check_timing`); resultados de área,
timing e potência documentados e analisados.

## 2. O que foi feito

### 2.1 Restrições (`syn/minisoc_top.sdc`)

| Clock | Origem | Período | Incerteza de setup |
|-------|--------|---------|--------------------|
| `clk` | porta `clk` | 0,5 ns (2 GHz) | 0,025 ns (5 %) |
| `sys_clk` | pino `u_pll/o_sys_clk` | 0,5 / 2,0 / 4,0 ns (ver 2.3) | 5 % do período |
| `spi_sclk` | porta `spi_sclk` | 40 ns (25 MHz) | 2,0 ns (5 %) |
| `mem_clk` | porta `mem_clk` | 5 ns (200 MHz) | 0,25 ns (5 %) |

- **Grupos assíncronos:** os quatro clocks em grupos separados
  (`set_clock_groups -asynchronous`). As travessias são feitas pelos
  sincronizadores verificados na análise de CDC da Semana 7; não há caminho
  síncrono entre domínios para o DC otimizar.
- **`sys_clk` na saída do PLL:** o clock é criado no pino de saída da
  caixa-preta, de onde nasce no chip real.
- **Incerteza de hold:** 0,02 ns em todos os clocks. A incerteza de setup
  modela jitter de ciclo + skew; o hold é checado na mesma borda e só sofre
  o skew, que é corrigido após o CTS.
- **Transição de clock:** 0,05 ns (estimativa antes do CTS).
- **Entradas e saídas:** 30 % do período da interface consumido fora do chip
  (12 ns no SPI, 1,5 ns na memória). `spi_miso` é referenciado à borda de
  descida, onde o SPI modo 0 o atualiza.
- **`rst_n`:** `set_false_path`, pois é assíncrono e sincronizado
  internamente.
- **Ambiente:** `INVX1_RVT` acionando as entradas de dados; carga de 5 fF
  nas saídas.

### 2.2 Script de síntese (`syn/scripts/dc.tcl`)

- **Biblioteca:** SAED32 RVT, corner típico `tt1p05v25c` (1,05 V, 25 °C).
- **Caixas-pretas:** `minisoc_pll_mock` e `minisoc_memory` não são lidos.
  - O PLL mock é um modelo de integração (LIM-PLL-01), não uma macro real.
  - A memória 1024×32 seria uma macro de SRAM. O PDK só tem
    `SRAM32x256_1rw`, que não corresponde à memória da especificação.
- **Compilação:** `compile_ultra -no_autoungroup`, que mantém a hierarquia
  para os relatórios por bloco e para a verificação formal.
- **Arquivo SVF:** é gravado para o Formality (Semana 9).
- **Relatórios** (em `syn/reports/sys_<MHz>mhz/`):
  - `qor`, `area`, `constraint`, `reference`, `clocks`, `design`, `fanout`;
  - timing por clock (`timing_clk`, `timing_sys_clk`, `timing_spi_sclk`) e
    `timing_hold`;
  - potência (`power`, `power_hier` e `power_wlm`, ver 2.4).
- **Saídas** (em `build/syn/sys_<MHz>mhz/`): netlist Verilog, `.ddc`, SDC
  mapeado e SVF.

### 2.3 Três frequências de `sys_clk`

O PLL oferece os divisores /1, /2, /4 e /8 sobre os 2 GHz do `clk`. A síntese
roda em três pontos:

- **2000 MHz (/1):** o pior caso do Block Guide.
- **500 MHz (/4).**
- **250 MHz (/8).**

Uso: `make syn`, para as três frequências, ou `make syn-250` para uma só.

### 2.4 Estimativa de potência

A potência usa a atividade padrão do DC, sem SAIF: probabilidade estática
0,5 e taxa de transição 0,1 nas entradas e nas saídas das caixas-pretas.

**Problema encontrado.** Na primeira estimativa, a rede de clock somava 98 a
99 % da potência: 0,28 W a 250 MHz e 2,2 W a 2000 MHz.

- **Causa:** o modelo de carga de fio (`140000`, modo `enclosed`) extrapola a
  capacitância de fio da rede `sys_clk`, que tem 2 452 destinos, para cerca
  de 1 nF.
- **Conferência:** 1 nF × (1,05 V)² × 250 MHz ≈ 0,276 W, que é exatamente a
  potência interna reportada. Ela também cresce linearmente com a frequência
  do `sys_clk`.
- **Por que é irreal:** antes do CTS essa rede não existe. No chip, o clock é
  distribuído por uma árvore de buffers.

**Correção.** O `power_wlm.rpt` guarda a estimativa bruta como evidência. O
`power.rpt` zera a carga de fio das quatro redes de clock (`set_load 0`) e
mantém a carga dos pinos dos flip-flops. A potência da árvore de clock real
será medida após o CTS.

## 3. Resultados

Execução de 10/12/2026 com o Design Compiler X-2025.06-SP2.

### 3.1 Resumo por frequência de `sys_clk`

| | 2000 MHz (/1) | 500 MHz (/4) | **250 MHz (/8)** |
|---|---|---|---|
| Folga de setup no `sys_clk` | −3,12 ns | −0,77 ns | **+0,02 ns** ✅ |
| Caminho crítico no `sys_clk` | 3,57 ns | 2,64 ns | 3,75 ns |
| Caminhos violados no `sys_clk` | 2 440 | 810 | **0** |
| Folga de setup no `clk` (2 GHz) | −1,11 ns | −1,15 ns | −1,10 ns |
| Caminhos violados no `clk` | 403 | 403 | 403 |
| Folga de setup no `spi_sclk` | +25,5 ns | +25,5 ns | +25,5 ns |
| Violações de hold | 0 | 0 | 0 |
| Violações de DRC (transição/capacitância) | 0 | 0 | 0 |
| Células | 31 679 | 25 991 | 25 631 |
| Área de células (µm²) | 95 129 | 72 832 | **71 588** |
| Área com fios estimados (µm²) | 120 887 | 99 245 | 99 842 |
| Potência dinâmica | 45,9 mW | 16,6 mW | **11,7 mW** |
| Leakage | 8,38 mW | 6,27 mW | **6,00 mW** |
| Potência total | 54,2 mW | 22,9 mW | **17,7 mW** |

**Baseline adotado: `sys_clk` a 250 MHz.** É a única configuração em que o
motor AES fecha timing. Com 22 ciclos por bloco (Semana 6), a vazão é
128 bits / (22 × 4 ns) ≈ **1,45 Gb/s**.

### 3.2 Área por bloco (250 MHz)

| Bloco | Área (µm²) | % |
|-------|-----------:|--:|
| `minisoc_top`: sincronizadores e lógica de topo | 683 | 1,0 |
| `u_spi`: SPI e banco de registradores¹ | 7 099 | 9,9 |
| `u_aes`: FSM, contadores, registradores de configuração e controle | 11 683 | 16,3 |
| `u_aes/u_key_exp`: expansão de chave, 11 chaves de rodada¹ | 22 336 | 31,2 |
| `u_aes/u_dp`: datapath | 29 787 | 41,6 |
| ↳ `u_sb`: SubBytes (16 S-boxes) | 11 797 | 16,5 |
| ↳ `u_isb`: InvSubBytes (16 S-boxes inversas) | 11 758 | 16,4 |
| ↳ `u_imc`: InvMixColumns | 2 089 | 2,9 |
| ↳ `u_mc`: MixColumns | 1 194 | 1,7 |
| ↳ `u_ark`: AddRoundKey | 424 | 0,6 |
| ↳ `state_q` e muxes do datapath | 2 524 | 3,5 |
| ↳ `u_sr` / `u_isr`: ShiftRows | 0 | 0 |
| **Total** | **71 588** | 100 |

¹ Valores obtidos por diferença: o total do bloco pai menos os demais blocos
filhos e a lógica própria.

- **Lógica e flip-flops:** a área combinacional é de 50 344 µm². A área
  sequencial é de 21 244 µm², com 2 983 flip-flops.
- **Expansão de chave:** é o maior bloco depois do datapath, porque guarda as
  11 chaves de rodada pré-calculadas (1 408 flip-flops, Semana 4).
- **S-boxes:** as 32 S-boxes (cifra e decifra) ocupam 33 % do chip.
- **ShiftRows:** não ocupa área, pois é só fiação. Por isso aparecem os
  avisos UCN-1 e VO-4 (seção 4).

### 3.3 Caminhos críticos

- **`sys_clk` a 250 MHz:** de `u_aes/ctr_q[2]` para `u_aes/ctr_q[63]`. É o
  incremento de 64 bits do contador do modo CTR.
  - Com folga, o DC escolhe um somador pequeno, de propagação de carry.
  - A rodada do AES deixa de ser o caminho mais longo.
- **`sys_clk` a 500 MHz:** de `u_aes/mode_q` para `u_dp/state_q`, que é uma
  rodada completa do datapath.
  - O melhor que o DC conseguiu sob pressão foi 2,5 a 2,6 ns, o que limita o
    motor em torno de 350 MHz com uma rodada por ciclo.
- **`clk` a 2 GHz:** de `bd_prev_q[7]` para `bd_clk_q[2]`, que é o filtro de
  estabilidade e a conversão Gray→binário do BLOCKS_DONE.

| Componente do caminho | Atraso |
|---|---|
| Células: clock→Q, XNOR2, XNOR3, BUF, XOR2, AO21 | 0,39 ns |
| Fios, pelo modelo de carga `140000` | 1,14 ns (0,10 a 0,27 ns por fio) |
| Tempo disponível (0,5 − incerteza − setup) | 0,45 ns |

O atraso é dominado pelo modelo de carga de fio. Esse modelo é escolhido pela
área total do chip e atribui 0,25 ns até a um fio com um único destino. Só a
lógica (0,39 ns) caberia nos 0,45 ns.

### 3.4 Os 403 caminhos violados do `clk`

| Destino | Caminhos |
|---------|---------:|
| `u_spi/key_q`, `u_spi/iv_q` | 256 |
| `u_spi/counter_hi_q`, `counter_lo_q`, `num_blocks_q` | 96 |
| `u_spi/rd_data_q` | 32 |
| `bd_clk_q` (BLOCKS_DONE) | 9 |
| `mode_q`, `decrypt_q`, `start_q`, `pll_enable_q`, `pll_div_sel_q`, `mem_sel_aes_q`, `start_tgl_q` | 10 |

São todos os registradores graváveis do banco, mais o registrador de leitura
e o BLOCKS_DONE. O padrão é o mesmo em todos: o evento de quadro
(`tgl_sync_q[2] ^ tgl_sync_q[1]`) passa pela decodificação do endereço e
habilita a escrita em 32 flip-flops, sempre em um único ciclo de 0,5 ns e
com cerca de 0,25 ns por fio no modelo de carga.

### 3.5 Potência a 250 MHz

| Grupo | Dinâmica | Leakage | Total | % |
|-------|---------:|--------:|------:|--:|
| Rede de clock | 11,60 mW | 0,05 mW | 11,66 mW | 65,8 |
| Registradores | 0,02 mW | 2,44 mW | 2,46 mW | 13,9 |
| Lógica combinacional | 0,09 mW | 3,50 mW | 3,59 mW | 20,3 |
| **Total** | **11,72 mW** | **6,00 mW** | **17,72 mW** | 100 |

- **Rede de clock:** domina mesmo sem a carga de fio.
  - Cerca de 6 mW vêm do `clk` a 2 GHz, que fica ligado o tempo todo e
    alimenta o banco de registradores e os sincronizadores.
  - O resto vem do `sys_clk`, cuja parcela cresce linearmente com a
    frequência.
  - Isso motiva o clock gating da Semana 12: o banco de registradores só
    muda quando chega um quadro SPI, e o motor AES fica parado entre
    operações.
- **Lógica:** com a atividade padrão (0,1), a dinâmica da lógica fica quase
  zero, porque a atividade não se propaga pelos flip-flops do AES. Esse
  número não é realista. A potência dinâmica será refeita com SAIF da
  simulação no perfil de atividade da Semana 11, e o baseline será recalculado
  da mesma forma para a comparação da Semana 13.
- **Leakage:** cerca de 6 mW, um terço da potência. É o alvo do power gating
  da Semana 12 nos períodos ociosos do motor AES.

### 3.6 Avisos do DC (250 MHz)

| Aviso | Qtde | Justificativa |
|-------|-----:|---------------|
| UCN-1 | 256 | `minisoc_aes_shift_rows` e `inv_shift_rows` só ligam entrada à saída (permutação de bytes) |
| VO-4 | 1 | os mesmos fios diretos aparecem como `assign` na netlist |
| UID-341, LINK-5, LBR-1 | 29 / 10 / 12 | referências não resolvidas: as duas caixas-pretas (PLL e memória), de propósito |
| PWR-428 | 1 | as saídas das caixas-pretas não têm atividade anotada |
| UID-401 | 46 | regras de projeto do `set_driving_cell` aplicadas às portas de entrada (informativo) |
| UISN-40 | 2 | o `compile_ultra` adiciona a biblioteca DesignWare (informativo) |
| ELAB-311 | 2 | `default` inalcançável no `case` das S-boxes (os 256 valores já estão cobertos) |
| TIM-134 | 1 | a rede `sys_clk` tem 2 452 destinos (clock ideal antes do CTS) |

Nenhum erro.

## 4. Problemas encontrados

- **Violações de hold artificiais.** Na primeira execução havia 90 violações
  de hold de até −1,89 ns no `spi_sclk`. A incerteza de 2 ns, que é de setup,
  também era aplicada ao hold. Separadas as incertezas, o hold ficou limpo.
- **Potência irreal na rede de clock.** Ver a seção 2.4.
  - O `set_clock_transition` sozinho não mudou o resultado.
  - A causa era a capacitância de fio extrapolada, não a transição.
- **Caixas-pretas sem direção de porta.** As portas das caixas-pretas não
  têm direção conhecida, por isso a rede `sys_clk` aparece como
  "multi-driver". Os caminhos entre a memória e o AES não são temporizados.
  Com uma macro real de SRAM, os tempos viriam da `.lib` da macro.

## 5. Conclusões e ações

1. **O motor AES fecha timing a 250 MHz (/8)**, mas não a 500 MHz nem a
   2 GHz, porque faz uma rodada inteira por ciclo.
   - Para operar com /1 ou /2 seria preciso dividir a rodada em estágios com
     registradores.
   - Isso dobra ou quadruplica a latência por bloco e aumenta a área.
   - **Proposta:** usar `PLL_DIV_SEL = 11` (/8) como modo de operação, a
     confirmar com o Block Guide [Dúvida 20].
2. **O domínio `clk` (2 GHz) não fecha com o modelo de carga de fio.** Ações
   possíveis:
   - **Síntese topográfica** (DC com dados físicos), que dá atrasos de fio
     realistas para o caminho do BLOCKS_DONE.
   - **Mudanças no RTL v1.1** (Semana 10):
     - registrar o evento de quadro e a decodificação do endereço antes de
       habilitar a escrita;
     - fazer a conversão Gray→binário do BLOCKS_DONE em dois estágios com
       registradores;
     - fazer a leitura do banco também em dois estágios com registradores.
     O protocolo SPI permite isso, porque o próximo quadro só chega dezenas de
     ciclos depois.
3. **Potência:** a rede de clock domina, o que motiva o clock gating da
   Semana 12. O leakage, um terço do total, é o alvo do power gating. A
   potência dinâmica será refeita com SAIF.

## 6. Próximos passos (Semana 9)

- Verificação formal de equivalência (Formality) entre o RTL v1.0 e a netlist
  de 250 MHz, usando o SVF gravado pela síntese.
- Depuração de match/verify e exercício de diagnóstico.
