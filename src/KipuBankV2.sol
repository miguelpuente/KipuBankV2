// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

/// @title KipuBankV2 - Multi-asset Vault con Pausable, Rate Limiting y Gestión de Capacidad Dinámica
/// @author Miguel Puente
/// @notice Contrato listo para producción que soporta actualizaciones (UUPS). Gestiona depósitos y
///         retiros de múltiples tokens, aplica un límite global de capacidad (Bank Cap) en USD
///         y usa oráculos Chainlink con validación de frescura.
/// @dev    - address(0) se usa como identificador para la moneda nativa (ETH/BNB/MATIC, etc.).
///         - Implementa AccessControlUpgradeable (no Enumerable) y el patrón Checks-Effects-Interactions.


// Core UUPS/Initializable imports
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol"; 
import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

// 2. Seguridad y Utilidades
import "@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC20/utils/SafeERC20Upgradeable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC20/IERC20Upgradeable.sol";

interface AggregatorV3Interface {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}

/**
 * @title KipuBankV2
 * @notice Contrato evolucionado de KipuBank con lógica avanzada de seguridad y gestión.
 */
contract KipuBankV2 is Initializable, AccessControlUpgradeable, ReentrancyGuardUpgradeable, PausableUpgradeable, UUPSUpgradeable {
    using SafeERC20Upgradeable for IERC20Upgradeable;

    /*//////////////////////////////////////////////////////////////
      ADMIN / CONTROL DE ACCESO (OpenZeppelin)
    //////////////////////////////////////////////////////////////*/

    /// @dev Rol para administradores con permisos de gestión (límites, rate limiting).
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    /// @dev Rol dedicado para configurar y actualizar los feeds de precios de Chainlink.
    bytes32 public constant PRICE_ORACLE_MANAGER = keccak256("PRICE_ORACLE_MANAGER");

    // Variables para la transferencia segura del DEFAULT_ADMIN_ROLE en 2 pasos.
    address public pendingDefaultAdmin;
    address private oldDefaultAdminToRevoke; // Almacena el admin actual para revocar en el paso 2.

    /*//////////////////////////////////////////////////////////////
      ERRORES PERSONALIZADOS
    //////////////////////////////////////////////////////////////*/
    // Errores claros para la gestión de gas (revertir sin Strings).
    error ZeroValueNotAllowed();
    error TokenNotSupported(address token);
    error BankCapUSDExceeded(uint256 bankCapUSD, uint256 attemptedBankUSD, uint256 currentBankUSD);
    error InsufficientBalance(address token, address account, uint256 available, uint256 required);
    error ExceedsWithdrawPerTx(address token, uint256 requested, uint256 limit);
    error ExceedsWithdrawPerPeriod(address token, uint256 requested, uint256 periodLimit);
    error TransferFailed(address to, uint256 amount);
    error InvalidPriceFeed(address token);
    error DecimalsConversionError(address token);
    error InvalidPrice(address token, int256 price);
    error PriceFeedStale(address token, uint256 updatedAt, uint256 maxDelay);
    error RecalibrationError(uint256 contractBalance, uint256 totalVaults);
    error TransferPendingAdminMismatch(address expected, address provided);
    error AdminTransferNotPending();

    /*//////////////////////////////////////////////////////////////
      CONSTANTS & IMMUTABLES
    //////////////////////////////////////////////////////////////*/
    
    /// @dev Decimales estándar para el valor en USD (8, ej. $1.00000000).
    uint8 public constant USD_DECIMALS = 8;
    
    /// @notice Límite máximo de antigüedad del oráculo en segundos antes de considerarlo obsoleto.
    uint256 public PRICE_FEED_MAX_DELAY; 
    
    /// @dev Periodo fijo de 1 día (86400 segundos) para el rate limiting de retiros.
    uint256 public constant PERIOD_LENGTH = 1 days;

    /*//////////////////////////////////////////////////////////////
      VARIABLES DE ALMACENAMIENTO (ESTADO)
    //////////////////////////////////////////////////////////////*/

    /// @notice El límite global de capacidad del banco, denominado en USD.
    uint256 public bankCapUSD;
    /// @dev Límite de retiro por token en una única transacción (en decimales nativos del token).
    mapping(address => uint256) public maxWithdrawPerTx;
    /// @dev Mapeo de saldos: token address => user address => cantidad.
    mapping(address => mapping(address => uint256)) private balances;
    /// @notice Valor total cacheado de todos los activos en el banco, denominado en USD.
    uint256 public totalBankValueUSD; 
    /// @dev Dirección del Chainlink V3 Aggregator para cada token.
    mapping(address => AggregatorV3Interface) public priceFeedForToken;
    /// @dev Decimales nativos para cada token soportado.
    mapping(address => uint8) public tokenDecimals;
    /// @dev Decimales del feed de precios de Chainlink (cacheado para optimizar gas).
    mapping(address => uint8) public priceFeedDecimals;

    // Rate Limiting por Usuario y Periodo
    /// @dev token => usuario => cantidad retirada en el periodo actual.
    mapping(address => mapping(address => uint256)) public withdrawnAmountPerPeriod; 
    /// @dev token => usuario => timestamp de inicio del periodo actual.
    mapping(address => mapping(address => uint256)) public periodStartTime; 
    /// @dev token => límite máximo de retiro por el periodo (en cantidad de token nativo).
    mapping(address => uint256) public maxWithdrawPerPeriod; 

    // Contadores de actividad
    uint256 public depositCount;
    uint256 public withdrawCount;
    mapping(address => uint256) public depositCountPerToken;

    /*//////////////////////////////////////////////////////////////
      EVENTOS
    //////////////////////////////////////////////////////////////*/
    event Deposit(address indexed token, address indexed account, uint256 amount, uint256 newBalanceToken, uint256 depositUsd);
    event Withdraw(address indexed token, address indexed account, address indexed to, uint256 amount, uint256 newBalanceToken, uint256 withdrawUsd);
    event PriceFeedSet(address indexed token, address indexed feed, uint8 tokenDecimals, uint8 feedDecimals);
    event MaxWithdrawPerTxSet(address indexed token, uint256 amount);
    event BankCapSet(uint256 oldCap, uint256 newCap);
    event TokenRecovered(address indexed token, address indexed to, uint256 amount);
    event NewDefaultAdminPending(address indexed currentAdmin, address indexed newAdmin);
    event DefaultAdminAccepted(address indexed oldAdmin, address indexed newAdmin);
    event MaxWithdrawPerPeriodSet(address indexed token, uint256 amount);
    event Recalibrated(uint256 oldTotalUSD, uint256 newTotalUSD);

    /*//////////////////////////////////////////////////////////////
      CONSTRUCTOR / INITIALIZER (Para Proxies UUPS)
    //////////////////////////////////////////////////////////////*/

    /// @notice Inicializa el contrato, configurando roles, la capacidad del banco y el retraso máximo del oráculo.
    /// @param _bankCapUSD El límite inicial de capacidad global en USD (USD_DECIMALS).
    /// @param _maxDelaySeconds Retraso máximo permitido para las actualizaciones del oráculo (e.g., 1800s).
    /// @param admin La dirección inicial que recibirá los roles de administrador.
    function initialize(uint256 _bankCapUSD, uint256 _maxDelaySeconds, address admin) public initializer {
        // Valida que los parámetros iniciales no sean cero.
        if (_bankCapUSD == 0 || admin == address(0) || _maxDelaySeconds == 0) revert ZeroValueNotAllowed();
        
        bankCapUSD = _bankCapUSD;
        PRICE_FEED_MAX_DELAY = _maxDelaySeconds; 

        // Inicializadores de OpenZeppelin
        __AccessControl_init();
        __Pausable_init();
        __UUPSUpgradeable_init();

        // Asignación inicial de roles
        _grantRole(DEFAULT_ADMIN_ROLE, admin); 
        _grantRole(ADMIN_ROLE, admin); 
        _grantRole(PRICE_ORACLE_MANAGER, admin); 

        // Definición de jerarquía de roles
        _setRoleAdmin(ADMIN_ROLE, DEFAULT_ADMIN_ROLE);
        _setRoleAdmin(PRICE_ORACLE_MANAGER, ADMIN_ROLE);
    }
    
    /// @dev Función requerida por el estándar UUPS. Solo el `DEFAULT_ADMIN_ROLE` puede autorizar la actualización.
    function _authorizeUpgrade(address newImplementation) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    /*//////////////////////////////////////////////////////////////
      ADMIN / CONTROL DE ACCESO
    //////////////////////////////////////////////////////////////*/

    /// @notice Inicia la transferencia del `DEFAULT_ADMIN_ROLE` a una nueva dirección (Paso 1).
    /// @param newAdmin La dirección que será el nuevo administrador.
    function transferDefaultAdminRole(address newAdmin) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newAdmin == address(0)) revert ZeroValueNotAllowed();
        oldDefaultAdminToRevoke = msg.sender;
        pendingDefaultAdmin = newAdmin;

        emit NewDefaultAdminPending(msg.sender, newAdmin);
    }

    /// @notice Completa la transferencia del `DEFAULT_ADMIN_ROLE` (Paso 2).
    /// @dev Debe ser llamada por la dirección establecida en `pendingDefaultAdmin`.
    function acceptDefaultAdminRole() external {

        // _msgSender() devuelve la dirección del usuario final, no del proxy.
        address newAdmin = _msgSender();

        // 1. CHECKS
        if (newAdmin != pendingDefaultAdmin) {
            revert TransferPendingAdminMismatch(pendingDefaultAdmin, newAdmin);
        }
        if (pendingDefaultAdmin == address(0)) {
            revert AdminTransferNotPending();
        }

        // Obtener el admin a revocar desde el almacenamiento (establecido en Step 1)
        address oldAdmin = oldDefaultAdminToRevoke; 

        // 2. EFFECTS / LOGIC
        
        // Otorgar el rol al nuevo admin.
        _grantRole(DEFAULT_ADMIN_ROLE, newAdmin);

        // Revocar el rol del administrador anterior, SOLO si no es la misma persona que acepta el rol.
        if (hasRole(DEFAULT_ADMIN_ROLE, oldAdmin) && oldAdmin != newAdmin) {
            _revokeRole(DEFAULT_ADMIN_ROLE, oldAdmin);
        }
        
        // Limpiar variables de estado pendientes.
        pendingDefaultAdmin = address(0);
        oldDefaultAdminToRevoke = address(0); 

        // 3. EVENTS
        emit DefaultAdminAccepted(oldAdmin, newAdmin);
    }

    /// @notice Establece o actualiza un feed de precios de Chainlink para un token, cacheando sus decimales.
    /// @param token Dirección del token.
    /// @param feed Dirección del AggregatorV3Interface.
    /// @param decimals Decimales nativos del token (e.g., 6 para USDC, 18 para WETH).
    function setPriceFeedAndDecimals(address token, AggregatorV3Interface feed, uint8 decimals) external onlyRole(PRICE_ORACLE_MANAGER) {
        if (address(feed) == address(0) || decimals == 0) revert InvalidPriceFeed(token);
        
        uint8 feedDecimals = feed.decimals(); // Consulta externa (Solo en la configuración)

        priceFeedForToken[token] = feed;
        tokenDecimals[token] = decimals;
        priceFeedDecimals[token] = feedDecimals; // Cache de decimales del FEED para optimizar _toUSD
        
        emit PriceFeedSet(token, address(feed), decimals, feedDecimals);
    }

    /// @notice Establece el límite de retiro por token para una única transacción.
    /// @param token Dirección del token.
    /// @param amount Cantidad máxima (en decimales nativos del token).
    function setMaxWithdrawPerTx(address token, uint256 amount) external onlyRole(ADMIN_ROLE) {
        maxWithdrawPerTx[token] = amount;
        emit MaxWithdrawPerTxSet(token, amount);
    }

    /// @notice Establece el límite de retiro por token por periodo (Rate Limiting).
    /// @param token Dirección del token.
    /// @param amount Límite de retiro por periodo (en decimales nativos del token).
    function setMaxWithdrawPerPeriod(address token, uint256 amount) external onlyRole(ADMIN_ROLE) {
        maxWithdrawPerPeriod[token] = amount;
        emit MaxWithdrawPerPeriodSet(token, amount);
    }

    /// @notice Cambia el límite global de capacidad del banco en USD.
    /// @param newCapUSD Nuevo límite de capacidad en USD (USD_DECIMALS).
    function setBankCap(uint256 newCapUSD) external onlyRole(ADMIN_ROLE) {
        if (newCapUSD == 0) revert ZeroValueNotAllowed();
        emit BankCapSet(bankCapUSD, newCapUSD);
        bankCapUSD = newCapUSD;
    }
    
    /// @notice Permite al administrador recuperar cualquier token ERC20 enviado por error al contrato.
    /// @param token Dirección del token ERC20 a recuperar.
    /// @param to Dirección de destino.
    /// @param amount Cantidad a transferir.
    function recoverERC20(address token, address to, uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (token == address(0)) revert TokenNotSupported(address(0)); // No se puede usar para moneda nativa
        if (to == address(0) || amount == 0) revert ZeroValueNotAllowed();

        IERC20Upgradeable(token).safeTransfer(to, amount);
        emit TokenRecovered(token, to, amount);
    }

    /// @notice Pausa todas las operaciones de depósito y retiro.
    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    /// @notice Reanuda todas las operaciones de depósito y retiro.
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }


    /*//////////////////////////////////////////////////////////////
      EXTERNAL: DEPOSIT / WITHDRAW
    //////////////////////////////////////////////////////////////*/

    /// @notice Permite depositar moneda nativa a través de una transferencia estándar.
    receive() external payable whenNotPaused nonReentrant {
        _depositETH(msg.sender, msg.value);
    }

    /// @notice Captura las llamadas que incluyen valor sin datos de función (depósito de ETH).
    fallback() external payable whenNotPaused nonReentrant {
        if (msg.value > 0) _depositETH(msg.sender, msg.value);
    }

    /// @notice Deposita un token ERC20 en la bóveda. Requiere aprobación previa del token.
    /// @param token Dirección del token.
    /// @param amount Cantidad a depositar.
    function depositToken(address token, uint256 amount) external nonReentrant whenNotPaused {
        if (amount == 0) revert ZeroValueNotAllowed(); // Validar antes de _deposit
        _deposit(token, msg.sender, amount);
    }

    /// @notice Retira tokens o moneda nativa a una dirección específica.
    /// @param token Dirección del token (address(0) para moneda nativa).
    /// @param amount Cantidad a retirar.
    /// @param to Dirección de destino.
    function withdraw(address token, uint256 amount, address payable to) external nonReentrant whenNotPaused {
        if (amount == 0 || to == address(0)) revert ZeroValueNotAllowed();
        uint256 userBal = balances[token][msg.sender];
        if (userBal < amount) revert InsufficientBalance(token, msg.sender, userBal, amount);

        // 1. CHECKS (Antes de modificar el estado)
        
        // Límite por Transacción
        uint256 txLimit = maxWithdrawPerTx[token];
        if (txLimit != 0 && amount > txLimit) revert ExceedsWithdrawPerTx(token, amount, txLimit);

        uint8 tDecimals = tokenDecimals[token];
        if (tDecimals == 0) revert TokenNotSupported(token);

        // Límite por Período (Rate Limiting)
        _checkAndProcessPeriodLimit(token, msg.sender, amount);

        // 2. EFFECTS (Modificación del estado)
        balances[token][msg.sender] = userBal - amount;
        uint256 usdValue = _toUSD(token, amount, tDecimals);
        // Disminución segura del valor total en USD, evitando underflow.
        totalBankValueUSD = (totalBankValueUSD >= usdValue) ? totalBankValueUSD - usdValue : 0; 
        withdrawCount += 1;

        // 3. INTERACTION (Transferencia)
        if (token == address(0)) {
            _safeSendETH(to, amount);
        } else {
            IERC20Upgradeable(token).safeTransfer(to, amount);
        }

        emit Withdraw(token, msg.sender, to, amount, balances[token][msg.sender], usdValue);
    }
    
    /*//////////////////////////////////////////////////////////////
      ADMIN / UTILITY VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Permite al administrador establecer el valor cacheado total del banco en USD.
    /// @dev Esta función es necesaria porque la recalibración automática de todos los saldos es inviable por gas.
    /// @dev El administrador DEBE calcular el valor correcto fuera de la cadena (off-chain) antes de llamar a esta función.
    /// @param newTotalUSD El valor total recalculado en USD (USD_DECIMALS).
    function setTotalBankValueUSD(uint256 newTotalUSD) external onlyRole(ADMIN_ROLE) {
        // Validación: aunque el admin es de confianza, se valida que el nuevo valor no exceda el límite,
        // a menos que se quiera permitir que la recalibración corrija un exceso previo.
        // Por seguridad, se mantiene la restricción.
        if (newTotalUSD > bankCapUSD) {
            revert BankCapUSDExceeded(bankCapUSD, newTotalUSD, bankCapUSD);
        }

        uint256 oldTotal = totalBankValueUSD;
        totalBankValueUSD = newTotalUSD;
        emit Recalibrated(oldTotal, newTotalUSD);
    }

    /// @notice Devuelve el saldo de un usuario para un token específico.
    /// @param token Dirección del token.
    /// @param account Dirección del usuario.
    function getBalance(address token, address account) external view returns (uint256) {
        return balances[token][account];
    }

    /// @notice Devuelve el límite de capacidad global del banco en USD.
    function getBankCapUSD() external view returns (uint256) {
        return bankCapUSD;
    }

    /// @notice Recupera el último precio y los decimales *cacheados* del feed de Chainlink.
    /// @dev Devuelve los decimales del feed almacenados en el contrato (`priceFeedDecimals`) por eficiencia.
    /// @param token Dirección del token.
    /// @return price El último precio (`int256`) del oráculo.
    /// @return feedDecimals Los decimales del feed de precios (del cache).
    function getLatestPrice(address token) public view returns (int256 price, uint8 feedDecimals) {
        AggregatorV3Interface feed = priceFeedForToken[token];
        if (address(feed) == address(0)) revert TokenNotSupported(token);
        
        // Consulta del oráculo: SÓLO el precio y otros metadatos (una llamada externa)
        (, int256 answer, , , ) = feed.latestRoundData();
        
        // Usa el valor cacheado del almacenamiento
        uint8 cachedDecimals = priceFeedDecimals[token];
        if (cachedDecimals == 0) revert DecimalsConversionError(token);
        
        // Devolver el precio del oráculo y los decimales del cache.
        return (answer, cachedDecimals); 
    }

    /*//////////////////////////////////////////////////////////////
      PRIVATE / INTERNAL HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Función auxiliar interna para depósitos de moneda nativa (ETH, etc.).
    /// @param sender Dirección que realiza el depósito.
    /// @param amount Cantidad de moneda nativa.
    function _depositETH(address sender, uint256 amount) internal {
        // Llama a la lógica unificada de depósito, usando address(0) como identificador de la moneda nativa.
        _deposit(address(0), sender, amount);
    }

    /// @dev Lógica unificada para depósitos (ETH y ERC20). Sigue el patrón Checks-Effects-Interactions.
    /// @param token La dirección del token.
    /// @param sender La dirección que deposita los fondos.
    /// @param amount La cantidad del depósito.
    function _deposit(address token, address sender, uint256 amount) internal {

        // 1. CHECKS (Verificaciones)
        
        if (amount == 0) revert ZeroValueNotAllowed();
        
        uint8 tDecimals = tokenDecimals[token];
        if (tDecimals == 0) revert TokenNotSupported(token); 
        
        // Cargar y verificar el valor en USD del depósito (Llama al oráculo)
        uint256 usdValue = _toUSD(token, amount, tDecimals); 
        uint256 newBankUSD = totalBankValueUSD + usdValue;

        // Verificar el límite global del banco ANTES de la Interacción/Effects
        if (newBankUSD > bankCapUSD) {
            revert BankCapUSDExceeded(bankCapUSD, newBankUSD, totalBankValueUSD);
        }

        // 2. EFFECTS (Actualización de Estado Local)
        
        // Actualizar los balances del usuario y del banco total
        balances[token][sender] += amount;
        totalBankValueUSD = newBankUSD; 
        depositCount += 1;
        depositCountPerToken[token] += 1;

        // 3. INTERACTIONS (Interacción Externa)
        
        if (token != address(0)) {
            // ERC20: Mover el token (Interacción Externa)
            // El remitente debe haber aprobado al contrato.
            IERC20Upgradeable(token).safeTransferFrom(sender, address(this), amount);
        } 
        // ETH: Ya fue transferido (msg.value) antes de llamar a esta función.
        
        emit Deposit(token, sender, amount, balances[token][sender], usdValue);
    }

    /// @dev Gestiona la lógica de límites de retiro por período (Rate Limiting).
    /// @param token La dirección del token.
    /// @param user La dirección del usuario.
    /// @param amount La cantidad a retirar.
    function _checkAndProcessPeriodLimit(address token, address user, uint256 amount) internal {
        uint256 limit = maxWithdrawPerPeriod[token];
        if (limit == 0) return; // Rate limiting desactivado si el límite es 0

        uint256 startTime = periodStartTime[token][user];
        uint256 withdrawn = withdrawnAmountPerPeriod[token][user];

        if (startTime == 0 || block.timestamp > startTime + PERIOD_LENGTH) {
            // Reiniciar el período
            periodStartTime[token][user] = block.timestamp;
            withdrawn = 0;
        }

        uint256 newWithdrawn = withdrawn + amount;
        if (newWithdrawn > limit) {
            revert ExceedsWithdrawPerPeriod(token, newWithdrawn, limit);
        }

        withdrawnAmountPerPeriod[token][user] = newWithdrawn;
    }

    /// @dev Convierte una cantidad de token a su valor en USD, aplicando validación de oráculo y escalado de decimales.
    /// @param token La dirección del token.
    /// @param amount La cantidad de token (en decimales nativos).
    /// @param tDecimals Los decimales nativos del token.
    /// @return usdAmount El valor en USD (USD_DECIMALS).
    function _toUSD(address token, uint256 amount, uint8 tDecimals) internal view returns (uint256 usdAmount) {
        AggregatorV3Interface feed = priceFeedForToken[token];
        if (address(feed) == address(0)) revert TokenNotSupported(token);

        ( , int256 priceInt, , uint256 updatedAt, ) = feed.latestRoundData(); 
        
        // **Optimización de Gas:** Leer decimales del cache
        uint8 feedDecimals = priceFeedDecimals[token]; 
        if (feedDecimals == 0) revert DecimalsConversionError(token); 

        // Validación de Frescura del Oráculo
        if (block.timestamp > updatedAt + PRICE_FEED_MAX_DELAY) {
            revert PriceFeedStale(token, updatedAt, PRICE_FEED_MAX_DELAY);
        }
        if (priceInt <= 0) revert InvalidPrice(token, priceInt);

        uint256 price = uint256(priceInt);
        
        // 1. Escalar el precio a la referencia USD_DECIMALS (8).
        if (feedDecimals < USD_DECIMALS) {
            price = price * (10 ** uint256(USD_DECIMALS - feedDecimals));
        } else if (feedDecimals > USD_DECIMALS) {
            price = price / (10 ** uint256(feedDecimals - USD_DECIMALS));
        }
        
        // 2. Calcular el valor USD: (cantidad * precio_en_usd_decimals) / token_denominator
        uint256 denominator = 10 ** uint256(tDecimals);
        if (denominator == 0) revert DecimalsConversionError(token); 
        
        // Cálculo final usando aritmética de punto fijo.
        usdAmount = (amount * price) / denominator;
    }

    /// @dev Envía ETH de manera segura usando `call` y verificando el éxito.
    /// @param to Dirección de destino.
    /// @param amount Cantidad de ETH a enviar.
    function _safeSendETH(address payable to, uint256 amount) internal {
        (bool ok, ) = to.call{value: amount}("");
        if (!ok) revert TransferFailed(to, amount);
    }
}