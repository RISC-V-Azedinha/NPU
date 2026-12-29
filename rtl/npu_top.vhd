-------------------------------------------------------------------------------------------------------------
--
-- File: npu_top.vhd
-- 
-- ███╗   ██╗██████╗ ██╗   ██╗
-- ████╗  ██║██╔══██╗██║   ██║
-- ██╔██╗ ██║██████╔╝██║   ██║
-- ██║╚██╗██║██╔═══╝ ██║   ██║
-- ██║ ╚████║██║     ╚██████╔╝
-- ╚═╝  ╚═══╝╚═╝      ╚═════╝ 
--
-- Descrição: Neural Processing Unit (NPU) - TOP-LEVEL com o barramento vld/rdy original
--
--            Conduz o npu_engine por um barramento de um acesso por vez (vld/rdy, we, addr, data), com o
--            mesmo comportamento das versões anteriores:
--              - portas de dados: rdy no mesmo ciclo do vld (uma transferência por ciclo);
--              - registradores de controle: rdy registrado, um ciclo depois do vld, e só um acesso por
--                pedido; o mestre precisa baixar o vld antes do próximo (Edge Guard).
--
--            Para um SoC com AXI4-Lite, use o npu_axil. O mapa de registradores está em npu_engine.vhd.
--
-- Autor    : [André Maiolini]
-- Data     : [21/01/2026]
--
-------------------------------------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.npu_pkg.all;

entity npu_top is

    generic (

        ROWS        : integer := 4;                              -- Quantidade de Linhas do Array Sistólico
        COLS        : integer := 4;                              -- Quantidade de Colunas do Array Sistólico
        ACC_W       : integer := 32;                             -- Largura do Acumulador de Entrada
        DATA_W      : integer := 8;                              -- Largura do Dado de Saída
        QUANT_W     : integer := 32;                             -- Largura dos Parâmetros de Quantização
        FIFO_DEPTH  : integer := 2048;                           -- Define o tamanho da RAM (4KB = 1024 * 32b)
        DOUBLE_BUFFER : boolean := false;                        -- Retrocompatível: false = recursos originais
        IM2COL      : boolean := true                            -- false = NPU sem o hardware de im2col

    );

    port (

        -----------------------------------------------------------------------------------------------------
        -- Sinais de Controle e Sincronização
        -----------------------------------------------------------------------------------------------------

        clk         : in  std_logic;                             -- Clock do sistema
        rst_n       : in  std_logic;                             -- Reset síncrono (ativo em nível baixo)
        soc_en_i    : in  std_logic := '1';                      -- Sinal de ENABLE (default '1': testbenches que não conectam continuam habilitadas)

        -----------------------------------------------------------------------------------------------------
        -- Interface para Mapeamento em Memória (MMIO)
        -----------------------------------------------------------------------------------------------------

        vld_i       : in  std_logic;                             -- Valid
        rdy_o       : out std_logic;                             -- Ready
        we_i        : in  std_logic;                             -- 1=Write, 0=Read
        addr_i      : in  std_logic_vector(31 downto 0);         -- Endereço
        data_i      : in  std_logic_vector(31 downto 0);         -- Dado vindo da CPU
        data_o      : out std_logic_vector(31 downto 0);         -- Dado indo para a CPU

        -----------------------------------------------------------------------------------------------------
        -- Interface para Interrupção (IRQ)
        -----------------------------------------------------------------------------------------------------

        irq_done_o  : out std_logic

        -----------------------------------------------------------------------------------------------------

    );

end entity npu_top;

architecture rtl of npu_top is

    signal s_addr     : std_logic_vector(7 downto 0);
    signal s_data_prt : boolean;
    signal s_wr_stall : std_logic;
    signal s_rd_stall : std_logic;
    signal s_stall    : std_logic;
    signal s_fire     : std_logic;                               -- O pedido é aceito neste ciclo
    signal s_wr_en    : std_logic;
    signal s_rd_en    : std_logic;
    signal r_rdy_ctl  : std_logic := '0';                        -- rdy registrado dos registradores de controle

begin

    s_addr     <= addr_i(7 downto 0);
    s_data_prt <= npu_is_data_port(s_addr);
    s_stall    <= s_wr_stall when we_i = '1' else s_rd_stall;

    -- Portas de dados: aceita no próprio ciclo. Controle: aceita uma vez por pedido.
    s_fire <= '1' when vld_i = '1' and s_stall = '0' and (s_data_prt or r_rdy_ctl = '0') else '0';

    s_wr_en <= s_fire and we_i;
    s_rd_en <= s_fire and not we_i;

    rdy_o  <= r_rdy_ctl when not s_data_prt else
              vld_i and not s_stall;

    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                r_rdy_ctl <= '0';
            elsif s_data_prt then
                r_rdy_ctl <= '0';
            elsif s_fire = '1' then
                r_rdy_ctl <= '1';
            elsif vld_i = '0' then
                r_rdy_ctl <= '0';
            end if;
        end if;
    end process;

    u_engine : entity work.npu_engine
        generic map (
            ROWS          => ROWS,
            COLS          => COLS,
            ACC_W         => ACC_W,
            DATA_W        => DATA_W,
            QUANT_W       => QUANT_W,
            FIFO_DEPTH    => FIFO_DEPTH,
            DOUBLE_BUFFER => DOUBLE_BUFFER,
            IM2COL        => IM2COL
        )
        port map (
            clk           => clk,
            rst_n         => rst_n,
            soc_en_i      => soc_en_i,
            wr_addr_i     => s_addr,
            wr_data_i     => data_i,
            wr_stall_o    => s_wr_stall,
            wr_en_i       => s_wr_en,
            rd_addr_i     => s_addr,
            rd_data_o     => data_o,
            rd_stall_o    => s_rd_stall,
            rd_en_i       => s_rd_en,
            irq_done_o    => irq_done_o
        );

end architecture rtl;
