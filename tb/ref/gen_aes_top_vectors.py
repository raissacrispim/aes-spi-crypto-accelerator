# Gera os vetores de referencia do minisoc_aes_top (modos ECB, CBC e CTR).
#
# Uso:
#   python3 tb/ref/gen_aes_top_vectors.py
#
# Saida: tb/vectors/aes_top_vectors.hex, lida pelo tb/minisoc_aes_top_tb.sv com
# $readmemh. Cada caso de teste e uma sequencia de palavras de 32 bits:
#   mode, decrypt, num_blocks,
#   KEY0..KEY3, IV0..IV3, COUNTER_HI, COUNTER_LO,
#   bloco de entrada (4 palavras por bloco, Word 0 = bits [127:96]) x num_blocks,
#   bloco esperado   (4 palavras por bloco)                         x num_blocks
# precedida por uma palavra com o numero de casos.
#
# Os modos seguem o Block Guide (secao 8.2) e a microarquitetura (secao 3.3):
#   ECB: Y = E(X) ou D(X)
#   CBC: cifra Y = E(X ^ c), c <- Y ; decifra Y = D(X) ^ c, c <- X ; c0 = IV
#   CTR: Y = X ^ E(IV ^ {64'b0, ctr}), ctr <- ctr + 1 (mod 2^64), ctr0 = COUNTER
#        (cifra e decifra identicas)

import os, sys, random

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import aes128_ref as aes  # noqa: E402

MODES = {"ECB": 0b000, "CBC": 0b001, "CTR": 0b101}


def to_int(b):
    return int.from_bytes(bytes(b), "big")


def to_bytes(x):
    return list(x.to_bytes(16, "big"))


def xor(a, b):
    return [p ^ q for p, q in zip(a, b)]


def run(mode, decrypt, key, iv, counter, blocks):
    out = []
    c = iv
    ctr = counter
    for x in blocks:
        if mode == "ECB":
            y = aes.dec(x, key) if decrypt else aes.enc(x, key)
        elif mode == "CBC":
            if decrypt:
                y = xor(aes.dec(x, key), c)
                c = x
            else:
                y = aes.enc(xor(x, c), key)
                c = y
        else:  # CTR
            ks = aes.enc(xor(iv, to_bytes(ctr)), key)
            y = xor(x, ks)
            ctr = (ctr + 1) % (1 << 64)
        out.append(y)
    return out


def words(b):
    v = to_int(b)
    return [(v >> (96 - 32 * i)) & 0xFFFFFFFF for i in range(4)]


def main():
    rnd = random.Random(2026)
    cases = []
    for mode in ("ECB", "CBC", "CTR"):
        for decrypt in (0, 1):
            for n in (1, 2, 256):
                key = [rnd.randrange(256) for _ in range(16)]
                iv = [rnd.randrange(256) for _ in range(16)]
                # Um caso de CTR comeca perto do limite de 2^64 para exercitar o wrap
                if mode == "CTR" and n == 256 and decrypt == 0:
                    counter = (1 << 64) - 100
                else:
                    counter = rnd.randrange(1 << 64)
                blocks = [[rnd.randrange(256) for _ in range(16)] for _ in range(n)]
                exp = run(mode, decrypt, key, iv, counter, blocks)
                cases.append((MODES[mode], decrypt, n, key, iv, counter, blocks, exp))

    # Autoverificacao: decifrar o resultado devolve a entrada
    for mode_val, decrypt, n, key, iv, counter, blocks, exp in cases:
        mode = [k for k, v in MODES.items() if v == mode_val][0]
        back = run(mode, 1 - decrypt if mode != "CTR" else decrypt, key, iv, counter, exp)
        assert back == blocks, f"modelo inconsistente em {mode}"

    out_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "vectors",
                            "aes_top_vectors.hex")
    with open(out_path, "w") as f:
        f.write(f"{len(cases):08x}\n")
        for mode_val, decrypt, n, key, iv, counter, blocks, exp in cases:
            hdr = [mode_val, decrypt, n] + words(key) + words(iv) + \
                  [(counter >> 32) & 0xFFFFFFFF, counter & 0xFFFFFFFF]
            for w in hdr:
                f.write(f"{w:08x}\n")
            for b in blocks:
                for w in words(b):
                    f.write(f"{w:08x}\n")
            for b in exp:
                for w in words(b):
                    f.write(f"{w:08x}\n")
    print(f"{len(cases)} casos gravados em {os.path.normpath(out_path)}")


if __name__ == "__main__":
    main()
