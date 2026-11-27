# Relatório — Semana 5: SPI front-end e PLL mock

## 1. Objetivo da semana

Implementar o front-end SPI com o banco de registradores e o modelo do PLL,
conforme as seções 4.1, 5 e 6 do Block Guide, e verificar a escrita e a
leitura de todos os registradores via SPI e o travamento do PLL.

**Entregável:** RTL de `minisoc_spi` e `minisoc_pll_mock`, testbench e
relatório de lint.

**Critério de aceite:** todos os registradores R/W escritos e lidos via SPI;
registradores R não alterados por escrita; PLL travando nos quatro divisores;
lint sem erros e com avisos justificados.

## 2. O que foi feito

### 2.1 `minisoc_spi` (`rtl/minisoc_spi/minisoc_spi.sv`)

**Domínio `spi_sclk` (recepção e transmissão):**
- SPI Mode 0, MSB-first: MOSI amostrado na borda de subida; MISO atualizado
  na borda de descida.
- Registrador de deslocamento e contador de bits; ao 40º bit, o quadro
  `RWb | ADDR[5:0] | RSV | DATA[31:0]` é copiado para `frame_q` e o sinal
  `frame_tgl_q` é invertido.
- Os contadores de recepção e de transmissão são zerados com `spi_cs_n = 1`,
  de modo que cada quadro começa do zero.
- MISO = bit `39 − tx_cnt` de `{8'h00, rd_data_q}`; o bit 39 já está no MISO
  desde a descida de `spi_cs_n`.

**Travessia `spi_sclk` → `clk` (BG §5.3):** sincronização por toggle —
`frame_tgl_q` passa por 3 flip-flops no domínio `clk`; o XOR entre o 2º e o 3º
gera um pulso de um ciclo por quadro, no qual `frame_q` (estável) é
decodificado.

**Domínio `clk` (banco de registradores, BG §6):**

| Addr | Registrador | Acesso | Implementação |
|------|-------------|--------|---------------|
| 0x00–0x03 | KEY0–KEY3 | R/W | 32 bits cada → `o_key` (KEY0 = `[127:96]`) |
| 0x04–0x07 | IV0–IV3 | R/W | 32 bits cada → `o_iv` |
| 0x08–0x09 | COUNTER_HI/LO | R/W | → `o_counter[63:0]` |
| 0x0A | NUM_BLOCKS | R/W | 32 bits; a faixa 1..256 é validada pelo AES engine |
| 0x0B | AES_CONTROL | R/W | START[0] write-one-pulse (lido como 0), DECRYPT[1], MODE[4:2] |
| 0x0C | AES_STATUS | R | `{BLOCKS_DONE[11:3], ERROR[2], DONE[1], BUSY[0]}` |
| 0x0D | VERSION | R | `32'h0001_0000` (v1.0.0) [Dúvida 18] |
| 0x0E | SYSTEM_CONTROL | R/W | MEM_SEL_AES[0], PLL_ENABLE[1], PLL_DIV_SEL[3:2] |
| 0x0F | SYSTEM_STATUS | R | PLL_LOCKED[0] |

- **Escrita** (`RWb = 0`): atualiza o registrador endereçado; somente leitura e
  não mapeados são ignorados [Dúvida 17]. Bits reservados são lidos como 0.
- **Leitura** (`RWb = 1`): o valor do registrador endereçado é copiado para
  `rd_data_q` e enviado no MISO na transação seguinte (endereço NOP `0x3F`),
  nos bits `DATA[31:0]` da resposta [Dúvida 16]. Endereços não mapeados são
  lidos como 0.
- **START** gera `o_start` por exatamente um ciclo de `clk`.

### 2.2 `minisoc_pll_mock` (`rtl/minisoc_pll/minisoc_pll_mock.sv`)

- Divisor por contador: `PLL_DIV_SEL` = 00/01/10/11 → /1, /2, /4, /8
  (2 GHz, 1 GHz, 500 MHz, 250 MHz). O divisor é capturado enquanto o PLL está
  desabilitado.
- Com `PLL_ENABLE = 0`: `o_locked = 0` e `o_sys_clk` parado em 0.
- Após `PLL_ENABLE = 1`: um LFSR de 8 bits define um tempo de aquisição
  pseudoaleatório entre 16 e 79 ciclos de `clk` [Dúvida 15]; ao fim, `o_locked`
  sobe e o clock é liberado.
- **Liberação sem glitch:** o enable da saída só muda na borda de descida de
  `clk` e com o clock dividido em 0, evitando pulsos parciais no `sys_clk`.
- Modelo de integração (LIM-PLL-01): será caixa-preta na síntese.

### 2.3 Testbench `minisoc_spi_tb`

Um mestre SPI (25 MHz, quadros de 40 bits) acessa o `minisoc_spi`, ligado ao
`minisoc_pll_mock` (clk de 2 GHz).

| Verificação | Detalhe |
|-------------|---------|
| Valores de reset | todos os registradores = 0; VERSION = `0x00010000` |
| Registradores R/W | escrita e leitura via SPI dos 13 registradores R/W, com dois padrões, e conferência das saídas de configuração |
| Bits reservados | AES_CONTROL e SYSTEM_CONTROL leem 0 nos bits reservados |
| Somente leitura | escrita em AES_STATUS, VERSION e SYSTEM_STATUS ignorada; AES_STATUS reflete BUSY, DONE, ERROR e BLOCKS_DONE |
| START | pulso de exatamente um ciclo de `clk`; lido como 0; escrita com START = 0 não gera pulso |
| Não mapeado | escrita ignorada, leitura 0, sem efeito em outros registradores |
| PLL (BG §9, passos 8 e 9) | para /1, /2, /4 e /8: `sys_clk` parado com o PLL desabilitado; PLL_LOCKED lido via SPI após o enable; período de 0,5 / 1 / 2 / 4 ns; PLL_LOCKED volta a 0 ao desabilitar |

**Teste de mutação:** o testbench falhou com o bit do MISO deslocado, START
"preso" em 1, escrita permitida em registrador somente leitura, divisor /4
errado, `sys_clk` sem gate e PLL que nunca trava. Uma mutação (ler `start_q`
em AES_CONTROL) é equivalente — `start_q` já vale 0 no momento da leitura — e,
corretamente, não muda o comportamento.

## 3. Resultados

| Etapa | Resultado |
|-------|-----------|
| `minisoc_spi_tb` | **PASS** — 159 verificações; PLL travou em /1, /2, /4 e /8 com períodos de 0,5 / 1 / 2 / 4 ns |
| Testbenches anteriores (4) | **PASS** — 514 + 20 + 21 + 84 verificações |
| Lint `minisoc_spi` | 0 fatal, 0 error, 0 warning, 2 infos (após a correção da seção 4) |
| Lint `minisoc_pll_mock` | 0 fatal, 0 error, 0 warning, 2 infos |
| Lint dos demais módulos (9) | 0 fatal, 0 error, 0 warning, 2 infos em cada |
| Fluxo completo (`make test`) | `=== Fluxo concluido com sucesso ===` |

Ferramentas: SpyGlass X-2025.06-SP2 e VCS X-2025.06-SP2, em 27/11/2026. Logs
completos em `docs/reports/logs/`.

## 4. Problemas encontrados

- A seção 5 do Block Guide não define em quais bits do quadro de resposta o
  valor lido é enviado; adotou-se `DATA[31:0]` com os bits 39:32 em 0
  [Dúvida 16].
- O valor de VERSION e a faixa do tempo de lock do PLL não são definidos;
  adotaram-se `0x00010000` e 16 a 79 ciclos [Dúvidas 15 e 18].

- O lint do `minisoc_spi` apontou 1 warning, **STARC05-1.3.1.3
  (AsyncResetOtherUse)**: `spi_cs_n` era usado como reset assíncrono dos
  contadores de bits e também como dado (gate do MISO e condição do
  registrador de deslocamento). Os dois usos como dado eram redundantes — com
  `spi_cs_n = 1` os contadores ficam em 0, o MISO mostra o bit 39 da resposta
  (sempre 0) e nenhum quadro pode ser capturado — e foram removidos. O
  comportamento não mudou (mesmos testes passando).

## 5. Próximos passos (Semana 6)

- `minisoc_memory` (1024 × 32, single-port, ownership por MEM_SEL_AES).
- `minisoc_aes_top`: FSM, leitura/escrita in-place, modos ECB, CBC e CTR,
  detecção de configuração inválida.
- Testbench com 1, 2 e 256 blocos comparado com o modelo de referência em
  Python.
