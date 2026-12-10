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

Novo alvo `make cdc` (SpyGlass, goals `cdc/cdc_setup_check` e
`cdc/cdc_verify_struct`), com os quatro clocks declarados como domínios
assíncronos em `scripts/cdc/minisoc_top.sgdc`.

## 3. Resultados

| Etapa | Resultado |
|-------|-----------|
| `minisoc_top_tb` | **PASS** — 2 131 verificações (Icarus); _VCS: preencher_ |
| Testbenches anteriores (6) | _preencher após `make test` no servidor_ |
| Lint `minisoc_top` | _preencher após `make test` no servidor_ |
| Lint dos demais módulos (13) | _preencher após `make test` no servidor_ |
| CDC (`make cdc`) | _preencher após `make cdc` no servidor_ |

## 4. Problemas encontrados

- O Block Guide não define o comportamento de START com `MEM_SEL_AES = 0` ou
  sem o PLL travado; adotou-se ignorar [Dúvida 12].
- O número de ciclos de reset do `sys_clk` após o lock não é definido;
  adotaram-se 4 [Dúvida 14].

## 5. Próximos passos (Semana 8)

- SDC com os quatro clocks e os grupos assíncronos.
- PLL mock e memória como caixas-pretas na síntese.
- Síntese do RTL v1.0 e relatório de baseline (área, timing, potência).
