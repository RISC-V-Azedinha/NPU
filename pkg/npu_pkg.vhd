library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package npu_pkg is

    -- =========================================================================
    -- Constantes Globais de Configuração
    -- =========================================================================
    
    -- Largura dos dados de entrada (Pixels e Pesos)
    constant DATA_WIDTH : integer := 8;
    
    -- Largura do acumulador (Somas parciais)
    -- Deve ser maior que DATA_WIDTH para evitar overflow imediato
    constant ACC_WIDTH  : integer := 32;

    -- Banco de bias: um vetor de bias (COLS valores) por tile de uma sequência (TILES com BIAS_PER_TILE)
    constant BIAS_TILES : integer := 8;

    -- =========================================================================
    -- Definição de Tipos Padrão
    -- =========================================================================
    
    -- Tipo para dados e pesos (Signed 8-bit)
    subtype npu_data_t is signed(DATA_WIDTH-1 downto 0);
    
    -- Tipo para acumulação (Signed 32-bit)
    subtype npu_acc_t is signed(ACC_WIDTH-1 downto 0);

    -- =========================================================================
    -- Mapa de registradores
    -- =========================================================================

    -- Portas de dados (DESC, W_PORT, I_PORT, O_DATA, IMG): atendem um acesso por ciclo. Os demais
    -- endereços são registradores de controle, que só aceitam acesso com o processador de comandos parado.
    function npu_is_data_port(addr : std_logic_vector(7 downto 0)) return boolean;

end package npu_pkg;

package body npu_pkg is

    function npu_is_data_port(addr : std_logic_vector(7 downto 0)) return boolean is
    begin
        return addr = x"0C" or addr = x"10" or addr = x"14" or addr = x"18" or addr = x"1C";
    end function;

end package body npu_pkg;
