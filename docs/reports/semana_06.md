# Relatório — Semana 6: AES engine e memória compartilhada

## 1. Objetivo da semana

Implementar a memória compartilhada e o AES engine completo, conforme as
seções 7 e 8 do Block Guide: captura da configuração no START, leitura e
escrita in-place dos blocos, modos de operação e sinais de status.

**Entregável:** RTL de `minisoc_memory` e `minisoc_aes_top`, modelo de
referência em software, testbench e relatório de lint.

**Critério de aceite:** ECB, CBC e CTR conferem com o modelo nos dois
sentidos, com 1, 2 e 256 blocos; ERROR nas configurações inválidas; lint sem
erros.

## 2. O que foi feito

### 2.1 `minisoc_memory` (`rtl/minisoc_mem/minisoc_memory.sv`)

- 1024 palavras × 32 bits, porta única, síncrona, sem reset.
- Escrita na borda de subida com `wr_en = 1`; leitura registrada, com o dado
  disponível no ciclo seguinte [Dúvida 2].
- **Ownership por `MEM_SEL_AES`** (BG §7.2): o mux seleciona endereço, dado,
  write-enable **e clock** de um único lado — `mem_clk` (interface MEMORY
  DATA) com 0, `sys_clk` (AES engine) com 1. Não há travessia de dados entre
  os dois domínios; a troca só deve ocorrer com os dois lados ociosos
  [Dúvida 4].
- O registrador de leitura é compartilhado: `mem_o_data` mostra o último valor
  lido mesmo com `MEM_SEL_AES = 1` [Dúvida 3].

### 2.2 `minisoc_aes_top` (`rtl/minisoc_aes/minisoc_aes_top.sv`)

Controle do AES engine no domínio `sys_clk`, com o `minisoc_aes_key_exp` e o
`minisoc_aes_dp` das Semanas 3–4.

```mermaid
stateDiagram-v2
    [*] --> IDLE
    IDLE --> CHECK: START (captura a configuração)
    CHECK --> FINISH: inválida / ERROR=1
    CHECK --> KEY_EXP: válida
    KEY_EXP --> READ: 11 round keys prontas
    READ --> RUN_START: 4 palavras lidas
    RUN_START --> RUN_WAIT
    RUN_WAIT --> WRITE: datapath done
    WRITE --> NEXT: 4 palavras escritas
    NEXT --> READ: ainda há blocos
    NEXT --> FINISH: último bloco
    FINISH --> IDLE: DONE=1, BUSY=0
```

| Estado | Ações | Ciclos de `sys_clk` |
|--------|-------|---------------------|
| `IDLE` | aguarda START; no START captura KEY, IV, COUNTER, MODE, DECRYPT e NUM_BLOCKS, limpa DONE/ERROR/BLOCKS_DONE e sobe BUSY | — |
| `CHECK` | configuração inválida → ERROR; válida → dispara a expansão de chave | 1 |
| `KEY_EXP` | aguarda as 11 round keys | 11 |
| `READ` | lê as palavras `4·blk + 0..3` (Word 0 = `[127:96]`) | 5 |
| `RUN_START` / `RUN_WAIT` | encadeamento de entrada, datapath, encadeamento de saída | 1 + 11 |
| `WRITE` | escreve as 4 palavras no mesmo endereço (in-place) | 4 |
| `NEXT` | `blk++`, `BLOCKS_DONE++` | 1 |
| `FINISH` | `DONE = 1` (até o próximo START), `BUSY = 0` | 1 |

**Modos (v1.0):**

| MODE | Modo | Entrada do datapath | Saída *Y* | Atualização |
|------|------|---------------------|-----------|-------------|
| 000 | ECB | X | E(X) ou D(X) | — |
| 001 | CBC cifra | X ⊕ chain | E(·) | chain ← Y |
| 001 | CBC decifra | X | D(X) ⊕ chain | chain ← X |
| 101 | CTR | IV ⊕ {64'b0, ctr} | X ⊕ E(·) | ctr ← ctr + 1 (mod 2^64) |

- `chain` começa com o IV e `ctr` com `COUNTER_HI/LO`; em CTR, `DECRYPT` é
  ignorado (cifra e decifra são a mesma operação) [Dúvida 5].
- **Configuração inválida:** `NUM_BLOCKS` fora de 1..256 ou `MODE` 110/111 →
  `ERROR = 1` e `DONE = 1`, sem acesso à memória [Dúvida 11].
- **Limitação conhecida da v1.0:** PCBC (010), CFB (011) e OFB (100) ainda não
  estão implementados e, por enquanto, também resultam em ERROR. Entram na
  Semana 10 (v1.1); a estrutura de encadeamento já os comporta.
- **START com BUSY = 1:** ignorado [Dúvida 10].
- **Desempenho:** 22 ciclos por bloco + ~14 por operação; 256 blocos em
  5 646 ciclos de `sys_clk` (medido na simulação).

### 2.3 Modelo de referência e vetores

- `tb/ref/gen_aes_top_vectors.py` estende o modelo AES-128 independente da
  Semana 4 (`tb/ref/aes128_ref.py`) com os modos ECB, CBC e CTR e gera
  `tb/vectors/aes_top_vectors.hex`: 18 casos (3 modos × cifra/decifra ×
  1, 2 e 256 blocos), com chaves, IVs, contadores e dados aleatórios
  (semente 2026). Um caso CTR começa em `COUNTER = 2^64 − 100` para exercitar
  o wrap do contador.
- O script se autoverifica: decifrar a saída devolve a entrada.

### 2.4 Testbench `minisoc_aes_top_tb`

A memória é carregada pela interface externa (`mem_clk`, clock independente),
o AES processa os blocos (`sys_clk`) e o resultado é lido de volta pela
interface externa.

| Verificação | Detalhe |
|-------------|---------|
| Modos | ECB, CBC e CTR, cifra e decifra, 1, 2 e 256 blocos: todas as palavras comparadas com o modelo |
| Status | BUSY no ciclo seguinte ao START; DONE limpo no START; ao fim ERROR = 0, BUSY = 0, BLOCKS_DONE = NUM_BLOCKS; BLOCKS_DONE nunca decresce |
| Limite da operação | a palavra logo após o último bloco não é alterada |
| Configuração inválida | NUM_BLOCKS = 0, 257 e 2^32−1; MODE 010, 011, 100, 110 e 111: ERROR = 1, DONE = 1, BLOCKS_DONE = 0, memória intacta |
| Recuperação | uma operação válida após um erro limpa ERROR |
| DONE | permanece em 1 até o próximo START |
| START com BUSY | START mantido/pulsado durante toda uma operação CBC, com outra configuração válida: resultado e BLOCKS_DONE inalterados |

**Teste de mutação** (15 mutações no `minisoc_aes_top`): o testbench falhou
em todas — CBC decifra encadeando Y, contador CTR sem incremento ou na metade
alta, CTR usando a decifra, NUM_BLOCKS = 257 aceito, PCBC aceito, DONE ou
ERROR não limpos no START, palavra perdida na leitura, palavra não escrita,
um bloco a menos, e START com BUSY recapturando o modo, o IV ou NUM_BLOCKS ou
reiniciando a operação. Duas mutações iniciais (recapturar a chave durante a
expansão, recapturar o IV num caso ECB) se mostraram equivalentes; o teste de
START com BUSY passou a usar um caso CBC para que o IV importe.

## 3. Resultados

| Etapa | Resultado |
|-------|-----------|
| `minisoc_aes_top_tb` | **PASS** — 6 445 verificações; 256 blocos em 5 646 ciclos de `sys_clk` |
| Testbenches anteriores (5) | **PASS** — 514 + 20 + 21 + 84 + 159 verificações |
| Lint `minisoc_memory` | 0 fatal, 0 error, 0 warning, 2 infos (após a correção da seção 4) |
| Lint `minisoc_aes_top` | 0 fatal, 0 error, 0 warning, 2 infos (após a correção da seção 4) |
| Lint dos demais módulos (11) | 0 fatal, 0 error, 0 warning, 2 infos em cada |
| Fluxo completo (`make test`) | `=== Fluxo concluido com sucesso ===` |

Ferramentas: SpyGlass X-2025.06-SP2 e VCS X-2025.06-SP2, em 27/11/2026. Logs
completos em `docs/reports/logs/`.

## 4. Problemas encontrados

- O Block Guide não define a latência de leitura da memória nem o valor de
  `mem_o_data` quando o AES é o dono; adotaram-se 1 ciclo e "último valor
  lido" [Dúvidas 2 e 3].
- Não está definido se uma configuração inválida também sinaliza DONE;
  adotou-se que sim, para o software que espera por DONE não ficar preso
  [Dúvida 11].

- O primeiro lint do `minisoc_memory` apontou 2 errors: **SYNTH_5273** — o
  array `mem_q` tem 32 768 bits, acima do limite padrão do SpyGlass para
  sintetizar memórias (`mthresh` = 4 096) — e, em consequência,
  **ErrorAnalyzeBBox** (módulo tratado como caixa-preta). O RTL está correto;
  o limite foi elevado com `set_option mthresh 65536` no projeto de lint
  (Makefile). Na síntese física, a memória será uma macro de SRAM.
- O lint do `minisoc_aes_top` apontou 3 warnings **W528** (sinal atribuído e
  não lido): `o_busy`/`o_ready` do key_exp e `o_busy` do datapath, que a FSM
  não usava (ela aguarda os pulsos `o_done`). Desconectar as portas trocou o
  aviso por **W287b** (porta de saída não conectada). A solução adotada foi
  usar os sinais como condições de segurança: em `CHECK` a expansão só é
  disparada com o key_exp livre (`!o_busy`) e em `RUN_START` o datapath só é
  disparado com as round keys prontas e o datapath livre
  (`o_ready && !o_busy`). Na operação normal as condições já são verdadeiras,
  então a latência não muda (mesmos testes passando, mesmos ciclos).

## 5. Próximos passos (Semana 7)

- `minisoc_top`: integração do SPI, PLL mock, AES engine e memória.
- Travessias de clock do plano da microarquitetura (START por toggle, status
  por 2FF, BLOCKS_DONE em Gray) e sequência de reset.
- Teste de integração seguindo a sequência do BG §9.
