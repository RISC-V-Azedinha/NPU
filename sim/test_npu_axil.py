# ==============================================================================
# File: test_npu_axil.py
# ==============================================================================
#
# >>> Descrição: Testes da interface AXI4-Lite (npu_axil).
#
#       A bateria funcional (test_npu_top.py) também roda no npu_axil:
#         make cocotb TOP=npu_axil TEST=test_npu_top
#       Aqui ficam os testes do que só existe no AXI:
#         1. Vazão: uma escrita por ciclo nas portas de dados e uma leitura por ciclo na O_DATA.
#         2. Canais independentes: escrita e leitura aceitas no mesmo ciclo.
#         3. Contrapressão: BREADY/RREADY e os VALIDs do mestre com pausas aleatórias, numa
#            multiplicação completa conferida contra o modelo de referência.
#
#       make cocotb TOP=npu_axil TEST=test_npu_axil
#
# ==============================================================================

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

import test_npu_top as T
from test_utils import log_header, log_info, log_success


async def start(dut):
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await T.reset_dut(dut)


async def burst_write(dut, addr, words):
    """Mantém AW/W válidos e conta os ciclos até a última palavra ser aceita (BREADY sempre em 1)."""
    dut.s_axil_bready.value = 1
    dut.s_axil_awaddr.value = addr
    i, cycles = 0, 0
    while i < len(words):
        dut.s_axil_wdata.value = words[i]
        dut.s_axil_awvalid.value = 1
        dut.s_axil_wvalid.value = 1
        await RisingEdge(dut.clk)
        cycles += 1
        if dut.s_axil_awready.value == 1:
            i += 1
        assert cycles < 10 * len(words) + 100, "escrita em rajada não avança"
    dut.s_axil_awvalid.value = 0
    dut.s_axil_wvalid.value = 0
    await ClockCycles(dut.clk, 2)
    return cycles


async def burst_read(dut, addr, n):
    """Mantém AR válido com RREADY em 1; devolve os dados e os ciclos até o último aceite."""
    dut.s_axil_rready.value = 1
    dut.s_axil_araddr.value = addr
    dut.s_axil_arvalid.value = 1
    data, accepted, cycles = [], 0, 0
    while len(data) < n:
        await RisingEdge(dut.clk)
        cycles += 1
        if dut.s_axil_rvalid.value == 1:
            data.append(int(dut.s_axil_rdata.value))
        if dut.s_axil_arready.value == 1:
            accepted += 1
            if accepted == n:
                dut.s_axil_arvalid.value = 0
        assert cycles < 10 * n + 100, "leitura em rajada não avança"
    await ClockCycles(dut.clk, 2)
    return data, cycles


@cocotb.test()
async def test_axil_vazao(dut):
    """Uma transferência por ciclo nas portas de dados, nos dois sentidos."""
    log_header("TESTE AXI: VAZÃO DAS PORTAS DE DADOS")
    await start(dut)
    eng = T.engine(dut)

    await T.mmio_write(dut, T.REG_CMD, T.CMD_RST_DMA_PTRS)
    n = 64
    cyc = await burst_write(dut, T.REG_WRITE_W, list(range(n)))
    assert int(eng.u_reg_file.r_wgt_wr_ptr.value) == n, "nem todas as palavras chegaram à RAM de pesos"
    assert cyc == n, f"{n} escritas levaram {cyc} ciclos"
    log_info(f"W_PORT: {n} escritas em {cyc} ciclos")

    # Quatro tiles num único START (sequenciador, entradas reaproveitadas): 16 palavras na FIFO
    K, NT = 6, 4
    A = [[random.randint(-20, 20) for _ in range(K)] for _ in range(4)]
    W = [[[random.randint(-20, 20) for _ in range(4)] for _ in range(K)] for _ in range(NT)]
    await T.npu_setup_config(dut, mult=1, shift=0, zero=0, bias=[0] * 4)
    await T.mmio_write(dut, T.REG_CMD, T.CMD_RST_DMA_PTRS)
    for k in range(K):
        await T.mmio_write(dut, T.REG_WRITE_A, T.pack_int8([A[r][k] for r in range(4)]))
    for t in range(NT):
        for k in range(K):
            await T.mmio_write(dut, T.REG_WRITE_W, T.pack_int8(W[t][k]))
    await T.mmio_write(dut, T.REG_CONFIG, K)
    await T.mmio_write(dut, T.REG_TILES, NT | T.TILES_RW_I)
    await T.mmio_write(dut, T.REG_OUT_CFG, T.OUT_ORDER)
    await T.mmio_write(dut, T.REG_CMD, T.CMD_START | T.CMD_ACC_CLEAR | T.CMD_RST_W_RD | T.CMD_RST_I_RD)
    while (await T.mmio_read(dut, T.REG_STATUS) & T.STATUS_DONE) == 0:
        await RisingEdge(dut.clk)

    data, cyc = await burst_read(dut, T.REG_READ_OUT, 16)
    rows = [T.unpack_int8(w) for w in data]
    for t in range(NT):
        exp = T.compute_ref(A, W[t], K, [0] * 4, 1, 0, 0, False)
        assert rows[4 * t:4 * t + 4] == exp, f"tile {t}: esperado {exp}, lido {rows[4 * t:4 * t + 4]}"
    assert cyc == 16 + 1, f"16 leituras levaram {cyc} ciclos (esperado 17: a última resposta vem um ciclo depois)"
    log_success(f"O_DATA: 16 leituras em {cyc - 1} ciclos (+1 da última resposta)")


@cocotb.test()
async def test_axil_canais_paralelos(dut):
    """Escrita na I_PORT e leitura do STATUS aceitas no mesmo ciclo."""
    log_header("TESTE AXI: LEITURA E ESCRITA NO MESMO CICLO")
    await start(dut)
    eng = T.engine(dut)
    await T.mmio_write(dut, T.REG_CMD, T.CMD_RST_DMA_PTRS)

    n = 64
    both = 0
    reads = 0
    dut.s_axil_bready.value = 1
    dut.s_axil_rready.value = 1
    dut.s_axil_awaddr.value = T.REG_WRITE_A
    dut.s_axil_araddr.value = T.REG_STATUS
    dut.s_axil_arvalid.value = 1
    i = 0
    while i < n:
        dut.s_axil_wdata.value = i
        dut.s_axil_awvalid.value = 1
        dut.s_axil_wvalid.value = 1
        await RisingEdge(dut.clk)
        w = dut.s_axil_awready.value == 1
        r = dut.s_axil_arready.value == 1
        if w:
            i += 1
        if r:
            reads += 1
        if w and r:
            both += 1
    dut.s_axil_awvalid.value = 0
    dut.s_axil_wvalid.value = 0
    dut.s_axil_arvalid.value = 0
    await ClockCycles(dut.clk, 2)

    assert int(eng.u_reg_file.r_inp_wr_ptr.value) == n, "nem todas as palavras chegaram à RAM de Inputs"
    assert both == n, f"só {both} de {n} ciclos aceitaram leitura e escrita juntas"
    log_success(f"{n} escritas e {reads} leituras, {both} ciclos com as duas")


def pausa(prob):
    """Gerador de pausas: 1 = segura o sinal neste ciclo."""
    while True:
        yield 1 if random.random() < prob else 0


async def driver_ready(dut, sig, prob):
    """Abaixa BREADY/RREADY em ciclos aleatórios."""
    g = pausa(prob)
    while True:
        getattr(dut, sig).value = 0 if next(g) else 1
        await RisingEdge(dut.clk)


async def rnd_write(dut, addr, data, prob):
    """Escrita com atrasos aleatórios antes do VALID e esperando a resposta B."""
    while random.random() < prob:
        await RisingEdge(dut.clk)
    dut.s_axil_awaddr.value = addr
    dut.s_axil_wdata.value = data & 0xFFFFFFFF
    dut.s_axil_awvalid.value = 1
    dut.s_axil_wvalid.value = 1
    while True:
        await RisingEdge(dut.clk)
        if dut.s_axil_awready.value == 1:
            break
    dut.s_axil_awvalid.value = 0
    dut.s_axil_wvalid.value = 0
    while True:
        await RisingEdge(dut.clk)
        if dut.s_axil_bvalid.value == 1 and dut.s_axil_bready.value == 1:
            return


async def rnd_read(dut, addr, prob):
    while random.random() < prob:
        await RisingEdge(dut.clk)
    dut.s_axil_araddr.value = addr
    dut.s_axil_arvalid.value = 1
    while True:
        await RisingEdge(dut.clk)
        if dut.s_axil_arready.value == 1:
            break
    dut.s_axil_arvalid.value = 0
    while True:
        await RisingEdge(dut.clk)
        if dut.s_axil_rvalid.value == 1 and dut.s_axil_rready.value == 1:
            return int(dut.s_axil_rdata.value)


@cocotb.test()
async def test_axil_contrapressao(dut):
    """Multiplicações completas com pausas aleatórias em todos os canais."""
    log_header("TESTE AXI: CONTRAPRESSÃO ALEATÓRIA")
    await start(dut)
    cocotb.start_soon(driver_ready(dut, "s_axil_bready", 0.4))
    cocotb.start_soon(driver_ready(dut, "s_axil_rready", 0.4))
    P = 0.3

    for run in range(6):
        K = random.randint(4, 40)
        A = [[random.randint(-128, 127) for _ in range(K)] for _ in range(4)]
        B = [[random.randint(-128, 127) for _ in range(4)] for _ in range(K)]
        bias = [random.randint(-1000, 1000) for _ in range(4)]
        mult, shift, relu = random.randint(1, 4), random.randint(4, 10), random.random() < 0.5

        await rnd_write(dut, T.REG_QUANT_MULT, mult, P)
        await rnd_write(dut, T.REG_QUANT_CFG, shift & 0x1F, P)
        await rnd_write(dut, T.REG_FLAGS, 1 if relu else 0, P)
        for i in range(4):
            await rnd_write(dut, T.REG_BIAS_BASE + 4 * i, bias[i], P)
        await rnd_write(dut, T.REG_CMD, T.CMD_RST_DMA_PTRS, P)
        for k in range(K):
            await rnd_write(dut, T.REG_WRITE_A, T.pack_int8([A[r][k] for r in range(4)]), P)
            await rnd_write(dut, T.REG_WRITE_W, T.pack_int8(B[k]), P)
        await rnd_write(dut, T.REG_CONFIG, K, P)
        await rnd_write(dut, T.REG_CMD, T.CMD_START | T.CMD_RST_W_RD | T.CMD_RST_I_RD | T.CMD_ACC_CLEAR, P)

        # Sem consultar o STATUS: a O_DATA segura a leitura até o resultado sair
        rows = [T.unpack_int8(await rnd_read(dut, T.REG_READ_OUT, P)) for _ in range(4)]
        got = list(reversed(rows))
        exp = T.compute_ref(A, B, K, bias, mult, shift, 0, relu)
        assert got == exp, f"execução {run} (K={K}): esperado {exp}, lido {got}"
        log_info(f"Execução {run + 1}: K={K}, ReLU={relu} correta")

    log_success("Resultados corretos com pausas aleatórias em AW/W, B, AR e R.")
