-------------------------------------------------------------------------------------------------------------
--
-- File: npu_axil.vhd
-- 
-- ███╗   ██╗██████╗ ██╗   ██╗
-- ████╗  ██║██╔══██╗██║   ██║
-- ██╔██╗ ██║██████╔╝██║   ██║
-- ██║╚██╗██║██╔═══╝ ██║   ██║
-- ██║ ╚████║██║     ╚██████╔╝
-- ╚═╝  ╚═══╝╚═╝      ╚═════╝ 
--
-- Descrição: Neural Processing Unit (NPU) - TOP-LEVEL com interface AXI4-Lite (escravo)
--
--            Os canais de escrita (AW/W/B) e de leitura (AR/R) são independentes e podem transferir no
--            mesmo ciclo: por exemplo, o DMA carrega Inputs pela I_PORT enquanto outro mestre esvazia a
--            O_DATA. Cada canal atende uma transação por ciclo enquanto o mestre aceita as respostas
--            (BREADY/RREADY em 1); as respostas B e R saem registradas, no ciclo seguinte ao aceite.
--
--              - Escrita: aceita AW e W juntos (AWREADY = WREADY), só palavras inteiras (WSTRB é ignorado,
--                como no barramento original, em que qualquer byte habilitado escreve a palavra).
--              - Leitura da O_DATA com a FIFO vazia e a NPU ocupada: o ARREADY espera o próximo resultado.
--              - Registradores de controle: esperam o programa de descritores terminar; escritas com a NPU
--                ocupada (BUSY) são ignoradas, como antes.
--              - Resposta sempre OKAY; endereços sem registrador leem zero.
--
--            Só os 8 bits menos significativos do endereço são decodificados. O mapa de registradores está
--            em npu_engine.vhd.
--
-- Autor    : [André Maiolini]
-- Data     : [28/12/2026]
--
-------------------------------------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.npu_pkg.all;

entity npu_axil is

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

        clk             : in  std_logic;                         -- Clock do sistema
        rst_n           : in  std_logic;                         -- Reset síncrono (ativo em nível baixo)
        soc_en_i        : in  std_logic := '1';                  -- ENABLE do SoC (pausa a NPU)

        -- AXI4-Lite: escrita
        s_axil_awaddr   : in  std_logic_vector(31 downto 0);
        s_axil_awprot   : in  std_logic_vector(2 downto 0) := "000";
        s_axil_awvalid  : in  std_logic;
        s_axil_awready  : out std_logic;
        s_axil_wdata    : in  std_logic_vector(31 downto 0);
        s_axil_wstrb    : in  std_logic_vector(3 downto 0) := "1111";
        s_axil_wvalid   : in  std_logic;
        s_axil_wready   : out std_logic;
        s_axil_bresp    : out std_logic_vector(1 downto 0);
        s_axil_bvalid   : out std_logic;
        s_axil_bready   : in  std_logic;

        -- AXI4-Lite: leitura
        s_axil_araddr   : in  std_logic_vector(31 downto 0);
        s_axil_arprot   : in  std_logic_vector(2 downto 0) := "000";
        s_axil_arvalid  : in  std_logic;
        s_axil_arready  : out std_logic;
        s_axil_rdata    : out std_logic_vector(31 downto 0);
        s_axil_rresp    : out std_logic_vector(1 downto 0);
        s_axil_rvalid   : out std_logic;
        s_axil_rready   : in  std_logic;

        irq_done_o      : out std_logic                          -- Pulso de um ciclo no fim da execução

    );

end entity npu_axil;

architecture rtl of npu_axil is

    signal s_wr_stall : std_logic;
    signal s_rd_stall : std_logic;
    signal s_rd_data  : std_logic_vector(31 downto 0);
    signal s_wr_acc   : std_logic;                               -- AW e W aceitos neste ciclo
    signal s_rd_acc   : std_logic;                               -- AR aceito neste ciclo
    signal r_bvalid   : std_logic := '0';
    signal r_rvalid   : std_logic := '0';
    signal r_rdata    : std_logic_vector(31 downto 0) := (others => '0');

begin

    -- Aceita quando o pedido está completo, a resposta anterior sai (ou já saiu) e o registrador não
    -- está ocupado. O READY depende do VALID, o que o AXI permite (o contrário não).
    s_wr_acc <= s_axil_awvalid and s_axil_wvalid and (not r_bvalid or s_axil_bready) and not s_wr_stall;
    s_rd_acc <= s_axil_arvalid and (not r_rvalid or s_axil_rready) and not s_rd_stall;

    s_axil_awready <= s_wr_acc;
    s_axil_wready  <= s_wr_acc;
    s_axil_arready <= s_rd_acc;

    s_axil_bvalid  <= r_bvalid;
    s_axil_bresp   <= "00";
    s_axil_rvalid  <= r_rvalid;
    s_axil_rdata   <= r_rdata;
    s_axil_rresp   <= "00";

    process(clk)
    begin
        if rising_edge(clk) then
            if rst_n = '0' then
                r_bvalid <= '0';
                r_rvalid <= '0';
            else
                if s_wr_acc = '1' then
                    r_bvalid <= '1';
                elsif s_axil_bready = '1' then
                    r_bvalid <= '0';
                end if;
                if s_rd_acc = '1' then
                    r_rvalid <= '1';
                    r_rdata  <= s_rd_data;
                elsif s_axil_rready = '1' then
                    r_rvalid <= '0';
                end if;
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
            wr_addr_i     => s_axil_awaddr(7 downto 0),
            wr_data_i     => s_axil_wdata,
            wr_stall_o    => s_wr_stall,
            wr_en_i       => s_wr_acc,
            rd_addr_i     => s_axil_araddr(7 downto 0),
            rd_data_o     => s_rd_data,
            rd_stall_o    => s_rd_stall,
            rd_en_i       => s_rd_acc,
            irq_done_o    => irq_done_o
        );

end architecture rtl;
