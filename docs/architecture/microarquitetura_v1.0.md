# Microarquitetura — MiniSoC AES (v1.0)

Documento de microarquitetura do MiniSoC AES. O Block Guide MiniSoC AES
v1.0.0 fixa as interfaces de topo, os módulos e arquivos, o mapa de
registradores e o protocolo SPI; este documento define **como** cada bloco é
implementado.

Referências às seções do Block Guide aparecem como **BG §n**. Pontos que
dependem de respostas às dúvidas registradas em `docs/reports/semana_02.md`
aparecem como **[Dúvida n]** e indicam a hipótese adotada.

## 1. Visão geral

```mermaid
flowchart LR
    subgraph EXT[Interfaces de topo]
        CLK[clk 2 GHz]
        RST[rst_n]
        SPIIF[spi_sclk / spi_cs_n / spi_mosi / spi_miso]
        MEMIF[mem_clk / mem_i_* / mem_o_data]
    end

    subgraph TOP[minisoc_top]
        RSTGEN[Sincronizadores de reset]
        subgraph SPI[minisoc_spi]
            SHIFT[Shift register 40 bits<br/>domínio spi_sclk]
            REGS[Banco de registradores<br/>domínio clk]
        end
        PLL[minisoc_pll_mock]
        subgraph AES[minisoc_aes_top — domínio sys_clk]
            FSM[FSM de controle]
            CHAIN[Encadeamento dos modos]
            DP[minisoc_aes_dp]
            KEY[minisoc_aes_key_exp]
        end
        MUX[Mux de ownership]
        MEM[minisoc_memory<br/>1024 x 32]
    end

    CLK --> PLL
    CLK --> REGS
    RST --> RSTGEN
    SPIIF <--> SHIFT
    SHIFT -- quadro / toggle --> REGS
    REGS -- PLL_ENABLE, PLL_DIV_SEL --> PLL
    PLL -- locked --> REGS
    PLL -- sys_clk --> AES
    REGS -- configuração, START --> AES
    AES -- BUSY, DONE, ERROR, BLOCKS_DONE --> REGS
    REGS -- MEM_SEL_AES --> MUX
    MEMIF <--> MUX
    AES <--> MUX
    MUX <--> MEM
```

| Bloco | Arquivo | Domínio de clock |
|-------|---------|------------------|
| Integração | `rtl/minisoc_top.sv` | — |
| SPI front-end e banco de registradores | `rtl/minisoc_spi/minisoc_spi.sv` | `spi_sclk` (recepção/transmissão) e `clk` (banco) |
| PLL mock | `rtl/minisoc_pll/minisoc_pll_mock.sv` | `clk` → gera `sys_clk` |
| AES engine | `rtl/minisoc_aes/minisoc_aes_top.sv` | `sys_clk` |
| Datapath AES-128 | `rtl/minisoc_aes/minisoc_aes_dp.sv` | `sys_clk` |
| Expansão de chave | `rtl/minisoc_aes/minisoc_aes_key_exp.sv` | `sys_clk` |
| Transformações de rodada | `rtl/minisoc_aes/minisoc_aes_{sbox,sub_bytes,shift_rows,mix_columns,add_round_key}.sv` e inversas | combinacionais |
| Memória compartilhada | `rtl/minisoc_mem/minisoc_memory.sv` | `mem_clk` ou `sys_clk`, conforme o dono |

## 2. Convenções

- **Estado AES:** byte *n* em `[127-8n -: 8]` (byte 0 em `[127:120]`), com
  *r* = *n* mod 4 e *c* = *n* div 4. A coluna *c* ocupa `[127-32c -: 32]`.
  É a mesma ordem de bytes do Block Guide: a Word 0 de um bloco é `[127:96]`
  (BG §7.1) e `KEY0 = cfg_key[127:96]` (BG §6).
- **Reset:** ativo em nível baixo, assíncrono na ativação e síncrono na
  liberação (em cada domínio).
- **Nomes:** entradas `i_*`, saídas `o_*`, registradores `*_q`, próximo
  estado `*_d`.

## 3. AES engine

### 3.1 Microarquitetura do datapath: iterativa, uma rodada por ciclo

O datapath (`minisoc_aes_dp`) tem **um registrador de estado de 128 bits** e
uma lógica de rodada combinacional reutilizada nas 10 rodadas.

```mermaid
flowchart LR
    IN[i_block] --> MUXIN{carga?}
    MUXIN --> ARK0[AddRoundKey rk0 ou rk10]
    ARK0 --> STATE[(state_q 128 bits)]
    STATE --> FWD[SubBytes → ShiftRows → MixColumns*]
    STATE --> INV[InvShiftRows → InvSubBytes]
    FWD --> SEL{decrypt?}
    INV --> SEL
    SEL --> ARK[AddRoundKey rk_r]
    ARK --> POST{decrypt e rodada menor que 10?}
    POST -- sim --> IMC[InvMixColumns]
    POST -- não --> STATE
    IMC --> STATE
    STATE --> OUT[o_block]
```

`*` MixColumns é omitido na rodada 10. Na decriptação a ordem segue a cifra
inversa da FIPS-197 (§5.3): InvShiftRows → InvSubBytes → AddRoundKey →
InvMixColumns (omitido na última rodada).

**Latência:** 1 ciclo de carga (AddRoundKey inicial) + 10 rodadas =
**11 ciclos de `sys_clk` por bloco**.

**Interface:**

| Sinal | Dir. | Descrição |
|-------|------|-----------|
| `i_start` | I | inicia o processamento de `i_block` (pulso) |
| `i_decrypt` | I | 0 = cifra, 1 = cifra inversa |
| `i_block[127:0]` | I | bloco de entrada |
| `o_rk_idx[3:0]` | O | índice da round key pedida à expansão de chave |
| `i_rk[127:0]` | I | round key correspondente |
| `o_block[127:0]` | O | bloco de saída (válido com `o_done` e estável até o próximo `i_start`) |
| `o_busy` | O | datapath processando um bloco (`i_start` é ignorado) |
| `o_done` | O | pulso de um ciclo ao fim do bloco |

**Justificativa.**

| Alternativa | Área | Latência/bloco | Comentário |
|-------------|------|----------------|------------|
| **Iterativa, 1 rodada/ciclo (escolhida)** | 1 lógica de rodada + 128 FFs | 11 ciclos | equilíbrio entre área e desempenho |
| Desenrolada (10 rodadas em hardware) | ~10× a lógica de rodada | 1 ciclo ou pipeline | área incompatível com o propósito do projeto |
| Iterativa por coluna (32 bits) | ~¼ da lógica de rodada | ~44 ciclos | menor área, controle mais complexo |

A arquitetura iterativa é a forma usual em IPs AES compactos, tem controle
simples (contador de rodadas) e deixa a lógica ociosa fácil de identificar
para as técnicas de baixo consumo (clock gating do `sys_clk` do engine quando
ocioso, Semana 12).

**Risco de timing.** O caminho crítico é uma rodada completa (S-box → ShiftRows
→ MixColumns → XOR, mais o mux cifra/decifra). Com `sys_clk` de até 2 GHz
(PLL_DIV_SEL = /1), esse caminho dificilmente fecha numa única rodada por
ciclo. As frequências-alvo serão definidas pelo instrutor (Semana 8); se o
timing não fechar, as opções são: (a) operar com divisores maiores; (b) dividir
a rodada em dois ciclos (registrador após SubBytes/ShiftRows). A interface
start/done do datapath não muda em nenhum dos casos.

### 3.2 Expansão de chave: pré-computada, uma vez por operação

O `minisoc_aes_key_exp` calcula as **11 round keys** uma vez, logo após o
START, e as guarda em um banco de 11 × 128 bits. O datapath lê a round key
pelo índice (`o_rk_idx`).

- A chave não muda durante uma operação (é capturada no START, BG §8.3), então
  as round keys são reaproveitadas pelos até 256 blocos.
- A expansão é iterativa: um ciclo de carga e uma round key por ciclo,
  **11 ciclos** por operação.
- Na decriptação, as chaves são simplesmente lidas em ordem inversa
  (rk10 → rk0), sem lógica adicional.
- A lógica de uma round key usa 4 S-boxes (SubWord), uma rotação (RotWord) e
  XORs; o `rcon` é gerado por `xtime` a cada round key.

**Interface:**

| Sinal | Dir. | Descrição |
|-------|------|-----------|
| `i_start` | I | inicia a expansão de `i_key` (pulso) |
| `i_key[127:0]` | I | chave AES-128 |
| `o_busy` | O | expansão em andamento |
| `o_ready` | O | as 11 round keys da última chave estão prontas |
| `o_done` | O | pulso de um ciclo ao fim da expansão |
| `i_rk_idx[3:0]` | I | índice da round key (0..10) |
| `o_rk[127:0]` | O | round key `i_rk_idx` (leitura combinacional) |

| Alternativa | Armazenamento | Custo por bloco | Decriptação |
|-------------|---------------|-----------------|-------------|
| **Pré-computada (escolhida)** | 1408 FFs (11 × 128) | nenhum | trivial (ordem inversa) |
| On-the-fly | 128 FFs + 128 (rk10) | lógica de expansão a cada rodada | exige agenda inversa de chave e guardar rk10 |

**Justificativa:** tira a lógica de expansão do caminho crítico da rodada,
simplifica a decriptação e o custo de 11 ciclos é amortizado em toda a
operação. O custo é a área do banco de chaves; ele será medido na síntese
(Semana 8) e a alternativa on-the-fly fica registrada como opção de redução de
área.

### 3.3 Modos de operação (encadeamento)

O encadeamento fica no `minisoc_aes_top`, em volta do datapath: um XOR na
entrada, um XOR na saída e um registrador de encadeamento `chain_q` de
128 bits, inicializado com o IV no START. Sendo *X* o bloco lido da memória e
*Y* o bloco escrito de volta (in-place, BG §8.3):

| MODE | Modo | `DECRYPT` | Entrada do datapath | Primitive | Saída *Y* | Próximo `chain_q` |
|------|------|-----------|---------------------|-----------|-----------|-------------------|
| 000 | ECB | 0 | X | E | E(X) | — |
| 000 | ECB | 1 | X | D | D(X) | — |
| 001 | CBC | 0 | X ⊕ chain | E | E(·) | Y |
| 001 | CBC | 1 | X | D | D(X) ⊕ chain | X |
| 010 | PCBC | 0 | X ⊕ chain | E | E(·) | X ⊕ Y |
| 010 | PCBC | 1 | X | D | D(X) ⊕ chain | X ⊕ Y |
| 011 | CFB | 0 | chain | E | X ⊕ E(chain) | Y |
| 011 | CFB | 1 | chain | E | X ⊕ E(chain) | X |
| 100 | OFB | — | chain | E | X ⊕ E(chain) | E(chain) |
| 101 | CTR | — | IV ⊕ {64'b0, ctr} | E | X ⊕ E(·) | ctr ← ctr + 1 |

- **v1.0:** ECB, CBC e CTR. PCBC, CFB e OFB entram na v1.1 (Semana 10), mas a
  estrutura acima já os comporta sem mudança de arquitetura.
- CFB, OFB e CTR usam apenas o primitive de cifragem [Dúvida 6]; CFB com
  segmento de 128 bits [Dúvida 7]; PCBC na definição usual [Dúvida 8].
- CTR: contador de 64 bits iniciado com `COUNTER_HI/LO`, zero-estendido e
  combinado por XOR com o IV (BG §8.2) [Dúvida 5].

### 3.4 FSM do `minisoc_aes_top`

```mermaid
stateDiagram-v2
    [*] --> IDLE
    IDLE --> CHECK: START (sincronizado)
    CHECK --> FINISH: configuração inválida / ERROR=1
    CHECK --> KEY_EXP: configuração válida
    KEY_EXP --> READ: 11 round keys prontas
    READ --> RUN_START: 4 palavras lidas
    RUN_START --> RUN_WAIT
    RUN_WAIT --> WRITE: datapath done
    WRITE --> NEXT: 4 palavras escritas
    NEXT --> READ: blk menor que NUM_BLOCKS
    NEXT --> FINISH: blk igual a NUM_BLOCKS
    FINISH --> IDLE: DONE=1, BUSY=0
```

| Estado | Ações | Duração (ciclos de `sys_clk`) |
|--------|-------|-------------------------------|
| `IDLE` | `BUSY = 0`; aguarda START; no START captura KEY, IV, COUNTER, MODE, DECRYPT, NUM_BLOCKS (BG §8.3), limpa DONE, ERROR, BLOCKS_DONE e sobe BUSY | — |
| `CHECK` | valida NUM_BLOCKS ∈ 1..256 e MODE implementado (v1.0: 000, 001, 101); inválida → ERROR; válida → dispara a expansão de chave | 1 |
| `KEY_EXP` | dispara a expansão de chave e aguarda | 11 |
| `READ` | lê as palavras `4·blk + 0..3` e monta o bloco (Word 0 = `[127:96]`) | 5 (memória síncrona, 1 ciclo de latência [Dúvida 2]) |
| `RUN_START` / `RUN_WAIT` | aplica o encadeamento de entrada, inicia o datapath, aguarda `o_done`, aplica o encadeamento de saída e atualiza `chain_q`/contador | 1 + 11 |
| `WRITE` | escreve as 4 palavras no mesmo endereço | 4 |
| `NEXT` | `blk++`, `BLOCKS_DONE++` | 1 |
| `FINISH` | `DONE = 1` (sticky até o próximo START aceito), `BUSY = 0` | 1 |

- **Endereçamento:** o bloco *i* ocupa os endereços `4i .. 4i+3`, a partir do
  endereço 0 (BG §7.1) [Dúvida 19].
- **Configuração inválida:** `ERROR = 1` e a operação termina sem acessar a
  memória (BG §8.2). Hipótese: `DONE` também é sinalizado, para que o software
  que espera por DONE (BG §9, passo 12) não fique preso [Dúvida 11].
- **START enquanto BUSY:** ignorado [Dúvida 10].
- **Modos não implementados na v1.0** (PCBC, CFB, OFB): tratados como
  configuração inválida até a v1.1 (Semana 10).
- **Desempenho medido:** 22 ciclos por bloco + ~14 por operação; 256 blocos
  em 5 646 ciclos de `sys_clk`.

## 4. SPI front-end e banco de registradores (`minisoc_spi`)

### 4.1 Domínio `spi_sclk`

- **Recepção:** registrador de deslocamento de 40 bits e contador de bits de
  6 bits. O MOSI é amostrado na **borda de subida** (Mode 0, MSB-first,
  BG §5.1).
- **Fim de quadro:** quando o contador chega a 40, o quadro é copiado para um
  registrador de captura (`frame_q`) e o sinal `frame_tgl` é **invertido**.
- **Transmissão:** o MISO é atualizado na **borda de descida**. No início de
  cada quadro, o registrador de saída é carregado com o valor de leitura
  preparado pelo domínio `clk`; o bit 39 é colocado no MISO assim que
  `spi_cs_n` desce, para estar válido na primeira borda de subida. O valor
  lido sai em `DATA[31:0]` da segunda transação [Dúvida 16].
- **Reset do domínio:** `spi_cs_n = 1` zera os contadores de bits de recepção
  e de transmissão (cada quadro começa do zero); os registradores de
  deslocamento e de captura usam `rst_n`.
- O MISO é `{8'h00, rd_data_q}[39 − tx_cnt]`, com `tx_cnt` avançando na borda
  de descida; com `spi_cs_n = 1`, o MISO fica em 0.

### 4.2 Domínio `clk` (always-on)

- O banco de registradores (BG §6) fica no domínio `clk`, que não depende do
  PLL (regra de bootstrap, BG §2.2).
- **Escrita:** ao detectar um quadro com `RWb = 0`, escreve `DATA` no endereço
  `ADDR`. Registradores somente leitura e endereços não mapeados não são
  alterados [Dúvida 17].
- **Leitura:** ao detectar um quadro com `RWb = 1`, copia o registrador de
  `ADDR` para `rd_data_q`, que será enviado na transação seguinte (com
  endereço NOP `0x3F`, BG §5.1).
- **START** (`AES_CONTROL[0]`) é *write-one-pulse*: gera um pulso de um ciclo
  de `clk`, não fica armazenado e é lido como 0.
- **Bits reservados** de AES_CONTROL e SYSTEM_CONTROL são lidos como 0.
  NUM_BLOCKS armazena os 32 bits escritos; a faixa 1..256 é validada pelo
  AES engine.
- **VERSION** = `32'h0001_0000` (v1.0.0) [Dúvida 18].

## 5. Domínios de clock e CDC

### 5.1 Domínios

| Clock | Origem | Usado por |
|-------|--------|-----------|
| `clk` | entrada, 2 GHz, always-on | banco de registradores, PLL mock, sincronizadores |
| `sys_clk` | PLL mock (`clk` / 1, 2, 4 ou 8), bloqueado até o lock | AES engine, memória quando `MEM_SEL_AES = 1` |
| `spi_sclk` | entrada, ≤ 25 MHz | recepção/transmissão SPI |
| `mem_clk` | entrada, ≤ 200 MHz | memória quando `MEM_SEL_AES = 0` |

Os quatro clocks são tratados como **assíncronos entre si** (inclusive `clk` e
`sys_clk`, porque o `sys_clk` é bloqueado/liberado dinamicamente).

### 5.2 Travessias

| Travessia | Sinal | Técnica |
|-----------|-------|---------|
| `spi_sclk` → `clk` | quadro recebido (40 bits) | **sincronização por toggle** (BG §5.3): `frame_tgl` passa por 2 FFs em `clk`; o XOR entre o 2º e o 3º FF gera um pulso de um ciclo; nesse pulso, `frame_q` é lido. `frame_q` está estável porque só muda após mais 40 bordas de `spi_sclk` (≥ 1,6 µs), muito mais do que os 3 ciclos de `clk` da sincronização. |
| `clk` → `spi_sclk` | `rd_data_q` (32 bits) | **quase-estático**: é escrito no domínio `clk` logo após o quadro de leitura e só é carregado no shift register no início do quadro seguinte, quando já está estável. |
| `clk` → `sys_clk` | START | **toggle**: o pulso de START inverte `start_tgl`, sincronizado com 2 FFs em `sys_clk` (mais 1 FF para detectar a mudança) e convertido de volta em pulso. Um pulso de nível não serviria: com `sys_clk` = `clk`/8, um pulso de 1 ciclo de `clk` poderia ser perdido. Após o reset do domínio `sys_clk`, a cadeia parte de 0 e copia o nível atual do toggle; essa diferença não é um START e é descartada nos 3 primeiros ciclos. O toggle só muda com `MEM_SEL_AES = 1` e o PLL travado (START fora dessas condições é ignorado) [Dúvida 12]. |
| `clk` → `sys_clk` | KEY, IV, COUNTER, MODE, DECRYPT, NUM_BLOCKS | **quase-estático**: capturados no START sincronizado (estado `IDLE`); o software não os altera durante a operação (BG §9), e o START chega ao `sys_clk` pelo menos 2 ciclos depois da última escrita. |
| `sys_clk` → `clk` | BUSY, DONE, ERROR | sincronizador de 2 FFs (sinais de nível). |
| `sys_clk` → `clk` | BLOCKS_DONE (9 bits) | contador em **código Gray** registrado no domínio `sys_clk`, sincronizado com 2 FFs e convertido de volta para binário em `clk` (muda no máximo um bit por vez). Um **filtro de estabilidade** só repassa o valor quando duas amostras seguidas coincidem; isso cobre a volta a 0 no START, que muda vários bits de uma vez. O valor muda no máximo a cada 22 ciclos de `sys_clk`, então o filtro nunca perde uma atualização. |
| `clk` → memória | MEM_SEL_AES | seleção do mux de ownership; o engine não precisa do sinal, porque o START só é repassado com `MEM_SEL_AES = 1`. |
| `clk` → `clk` (PLL) | `locked` | gerado no próprio domínio `clk` pelo PLL mock. |
| `mem_clk` × `sys_clk` | porta da memória | **sem travessia de dados**: o mux de ownership seleciona endereço, dado, write-enable **e clock** de um único lado (BG §7.2). A troca só ocorre com os dois lados ociosos (regra de exclusão mútua, BG §7.2). O mux de clock é simples: um eventual pulso estreito na troca acontece com `wr_en = 0` dos dois lados e só faz uma leitura, sem alterar o conteúdo [Dúvida 4]. Um mux sem glitch exigiria os dois clocks ativos, e o `sys_clk` fica parado com o PLL desligado. |

A análise de CDC com o SpyGlass (`make cdc`, restrições em `scripts/cdc/`)
roda nos dois modos da memória (`MEM_SEL_AES` = 1 e 0) e não encontra
travessias sem sincronização; os warnings restantes estão justificados no
relatório da Semana 7.

## 6. PLL mock e sequência de reset

### 6.1 `minisoc_pll_mock` (BG §4.1)

- **Divisor:** contador em `clk` gera `clk`/1, /2, /4 ou /8 conforme
  `PLL_DIV_SEL`.
- **Lock:** com `PLL_ENABLE = 1`, um LFSR de 8 bits livre desde o reset define
  um número pseudoaleatório de ciclos de `clk` (16 a 79) até `o_locked = 1`
  [Dúvida 15]. Com `PLL_ENABLE = 0`, `o_locked = 0`.
- **PLL_DIV_SEL** é capturado enquanto o PLL está desabilitado; para mudar o
  divisor, desabilita-se e habilita-se de novo.
- **Liberação do clock:** `sys_clk` só oscila com `o_locked = 1`. O enable da
  saída muda na borda de descida de `clk` e apenas com o clock dividido em 0,
  de modo que a liberação e o bloqueio não geram pulsos parciais (glitch). É um modelo de
  integração (LIM-PLL-01), não uma macro física; na síntese é tratado como
  caixa-preta (Semana 8).

### 6.2 Sequência de reset (BG §4.2)

```mermaid
sequenceDiagram
    participant R as rst_n
    participant C as domínio clk
    participant P as PLL
    participant S as domínio sys_clk
    R->>C: rst_n = 0 - reset assíncrono de todos os domínios
    R->>C: rst_n = 1 - liberação sincronizada em clk (2 FFs)
    C->>P: software programa PLL_DIV_SEL, PLL_ENABLE = 1
    P->>S: o_locked = 1 - sys_clk liberado
    S->>S: reset mantido por N ciclos de sys_clk
    S->>S: liberação - AES engine pronto
```

- Cada domínio tem seu **sincronizador de reset** (ativação assíncrona,
  liberação síncrona com 2 FFs).
- O reset do domínio `sys_clk` vem de `sys_run_q`, um FF em `clk` que copia
  `o_locked` (já com o reset de `clk`): enquanto o PLL não trava, o domínio
  fica em reset. Desligar o PLL coloca o domínio em reset de novo.
- Depois do lock, o reset é mantido por **N = 4 ciclos de `sys_clk`** (cadeia
  de FFs) antes de ser liberado, garantindo inicialização determinística
  [Dúvida 14].
- Domínio `spi_sclk`: reset por `rst_n` e reinício do quadro com
  `spi_cs_n = 1`.
- A memória **não tem reset** (BG §3, §7.3).

## 7. Memória compartilhada (`minisoc_memory`, BG §7)

- 1024 × 32 bits, porta única, síncrona: escrita na borda ativa com
  `wr_en = 1`; leitura com o dado disponível no ciclo seguinte [Dúvida 2].
- Mux de ownership por `MEM_SEL_AES`: 0 → interface MEMORY DATA (`mem_clk`),
  1 → AES engine (`sys_clk`).
- `mem_o_data` com `MEM_SEL_AES = 1`: mantém o último valor lido — o
  registrador de leitura é compartilhado pelos dois lados [Dúvida 3].

## 8. Verificação planejada

| Semana | Testbench | Foco |
|--------|-----------|------|
| 2–3 | `minisoc_aes_sbox_tb`, `minisoc_aes_sub_shift_tb`, `minisoc_aes_round_tb` | transformações e cifra completa (FIPS-197) |
| 4 | `minisoc_aes_dp_tb` | datapath e expansão de chave, nos dois sentidos |
| 5 | `minisoc_spi_tb` | escrita/leitura de todos os registradores via SPI, PLL nos 4 divisores |
| 6 | `minisoc_aes_top_tb` | ECB, CBC e CTR com 1, 2 e 256 blocos contra modelo de referência em Python; ERROR |
| 7 | `minisoc_top_tb` | 14 passos do modelo de programação (BG §9) |

## 9. Pontos em aberto

As hipóteses marcadas com **[Dúvida n]** correspondem à lista do relatório da
Semana 2 e serão confirmadas com o instrutor. Acrescenta-se:

19. O primeiro bloco fica no endereço 0 da memória, ou existe um endereço base
    configurável?

## Histórico

| Versão | Data | Descrição |
|--------|------|-----------|
| 1.0 | 06/11/2026 | Primeira versão: datapath iterativo, expansão pré-computada, FSM, CDC e reset |
| 1.1 | 13/11/2026 | Interfaces do `minisoc_aes_dp` e do `minisoc_aes_key_exp` conforme a implementação; latência da expansão corrigida para 11 ciclos |
| 1.2 | 27/11/2026 | Detalhes do SPI (MISO, bits reservados, VERSION) e do PLL mock (faixa de lock, captura do divisor, liberação sem glitch) conforme a implementação |
| 1.3 | 27/11/2026 | FSM do `minisoc_aes_top` conforme a implementação (captura no IDLE, RUN em dois estados, desempenho medido); modos não implementados na v1.0 tratados como inválidos; memória com registrador de leitura compartilhado |
| 1.4 | 10/12/2026 | Integração no `minisoc_top`: descarte do START após o reset do `sys_clk`, filtro de estabilidade do BLOCKS_DONE, START condicionado a `MEM_SEL_AES` e ao lock, reset do `sys_clk` por `sys_run_q`, mux de clock simples da memória |
