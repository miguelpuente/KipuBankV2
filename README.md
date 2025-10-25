# 🏦 KipuBankV2 — Multi-Asset Smart Vault (UUPS & Chainlink-Powered)

## Descripción General

KipuBankV2 es una versión profesional y **actualizable (UUPS)** del contrato original KipuBank, diseñado para servir como una **bóveda multi-activo segura**, con soporte para tokens **ERC-20** y monedas nativas (ETH/BNB/MATIC).

La nueva arquitectura se basa en contratos abstractos, interfaces estandarizadas y librerías OpenZeppelin, garantizando un diseño modular, auditable y listo para entornos de producción Web3.

***

## Principales Mejoras sobre KipuBank V1

| Categoría | KipuBank V1 | KipuBank V2 |
| :--- | :--- | :--- |
| **Moneda Soportada** | Solo ETH | **Multi-activo (ETH + ERC-20)** |
| **Arquitectura** | Contrato monolítico | Modular con interfaces y librerías (UUPS) |
| **Oráculos** | No disponible | **Integración con Chainlink AggregatorV3** |
| **Capacidad Global** | Límite fijo en ETH | **Límite dinámico en USD** |
| **Rate Limiting** | No disponible | **Límite diario por token y usuario** |
| **Admin Roles** | Sin jerarquía | Roles jerárquicos con `AccessControlUpgradeable` |
| **Pausable / UUPS** | No | **Sí** (pausable + actualizable) |
| **Seguridad** | ReentrancyGuard + CEI | Añade validación de feeds, control de acceso, recuperación segura de tokens |

***

## Arquitectura del Contrato

### Herencia Principal

El contrato `KipuBankV2` hereda de los siguientes componentes clave de OpenZeppelin:

* **`Initializable`**: Permite la inicialización de contratos proxificados (UUPS).
* **`AccessControlUpgradeable`**: Define jerarquía de roles para funciones administrativas.
* **`PausableUpgradeable`**: Implementa el "circuit breaker" de seguridad.
* **`UUPSUpgradeable`**: Soporte nativo para la actualización de lógica del contrato.
* **`ReentrancyGuardUpgradeable`**: Previene ataques de reentrada.
* **`SafeERC20Upgradeable`**: Manejo seguro de tokens ERC-20.

### Interfaces Implementadas

* **`AggregatorV3Interface` (Chainlink)**: Fuente de precios descentralizada.

***

## Roles y Control de Acceso

El control de acceso se gestiona mediante roles jerárquicos de OpenZeppelin:

| Rol | Permisos |
| :--- | :--- |
| **`DEFAULT_ADMIN_ROLE`** | Despliegue, **upgrade** y recuperación de fondos. |
| **`ADMIN_ROLE`** | Configuración de límites (`bankCapUSD`, `maxWithdrawPerTx`, `maxWithdrawPerPeriod`) y recalibraciones. |
| **`PRICE_ORACLE_MANAGER`** | Alta / actualización de feeds de precios Chainlink. |

> El sistema incluye **transferencia segura de rol administrador en dos pasos** (`transferDefaultAdminRole` / `acceptDefaultAdminRole`).

***

## Funcionalidades Principales

### 1. Depósitos Multi-Token

Los usuarios pueden depositar **ETH** o **tokens ERC-20** con precios validados en USD. Cada depósito es convertido y sumado al balance total del banco (`totalBankValueUSD`).

* **Funciones:** `depositToken(address token, uint256 amount)` y `receive() external payable`.
* **Convención:** Soporte para `address(0)` como identificador de la moneda nativa.
* **Seguridad:** Validación de límites globales (`bankCapUSD`) y estricto uso del patrón **Checks-Effects-Interactions (C-E-I)**.

### 2. Retiros Seguros y Rate-Limited

Función: `withdraw(address token, uint256 amount, address payable to)`

Aplica límites para asegurar la liquidez y prevenir abusos:
* **Límite por Transacción:** `maxWithdrawPerTx`
* **Límite por Período (24h):** `maxWithdrawPerPeriod`

El retiro convierte el monto a USD para mantener el control de capacidad. Utiliza `_safeSendETH()` y `SafeERC20Upgradeable` para transferencias seguras.

### 3. Oráculos Chainlink Integrados

Cada token tiene su propio feed de precios, con validación de frescura:

* **Configuración:** `setPriceFeedAndDecimals(address token, AggregatorV3Interface feed, uint8 decimals)`
* **Validación:** Rechaza precios obsoletos (`PRICE_FEED_MAX_DELAY`) o negativos.
* **Eficiencia:** Cachea los decimales del feed para optimizar gas.
* **Conversión:** Convierte dinámicamente el valor a **8 decimales estándar (`USD_DECIMALS`)** para la contabilidad interna.

### 4. Administración del Banco

Funciones exclusivas del `ADMIN_ROLE` y `DEFAULT_ADMIN_ROLE`:

| Función | Descripción |
| :--- | :--- |
| `setBankCap(uint256 newCapUSD)` | Modifica la capacidad total del banco en USD. |
| `setMaxWithdrawPerTx(...)` | Ajusta límites por transacción para un token. |
| `setMaxWithdrawPerPeriod(...)` | Ajusta límites diarios para un token. |
| `setTotalBankValueUSD(...)` | **Recalibra** el valor total del banco (cálculo *off-chain* requerido). |
| `recoverERC20(...)` | Recupera tokens enviados por error (excluye moneda nativa). |
| `pause() / unpause()` | Pausa o reanuda operaciones (Circuit Breaker). |

***

## Despliegue

### Contrato desplegado en Ethereum Sepolia

[Clic aquí para ver despliegue](https://sepolia.etherscan.io/address/0x384b14c16f34324455a28eac994be3155c340467#code)

### Requisitos

* **Solidity:** `^0.8.25`
* **OpenZeppelin Upgradeable Contracts:** `^5.0.0`
* **Chainlink Feeds:** Accesibles en la red de destino.

### Inicialización (Proxy UUPS)

La función `initialize` se llama una sola vez al desplegar el Proxy:

```solidity
initialize(uint256 _bankCapUSD, uint256 _maxDelaySeconds, address admin)
```
| Parámetro | Tipo | Descripción |
| :--- | :--- | :--- |
| `_bankCapUSD` | uint256 | Capacidad total del banco en USD (8 decimales). |
| `_maxDelaySeconds` | uint256 | Máxima antigüedad aceptada de un feed de precios (en segundos). |
| `admin` | address | Dirección inicial que recibe todos los roles de administrador. |

    Ejemplo: initialize(1_000_00000000, 1800, 0xAdminAddress) Banco con límite global de 1M USD y oráculos con máximo 30 min de retraso.

#### Integración Off-Chain

- Compatible con Hardhat, Foundry y Remix IDE.
- La Interfaz ABI es estándar.
- Interactúa vía Web3.py o Web3.js o Ethers.js utilizando las direcciones del Proxy.

***

## Seguridad

KipuBankV2 aplica múltiples patrones y controles de seguridad para la máxima protección:

| Característica de Seguridad | Patrón Aplicado |
| :--- | :--- |
| Patrón C-E-I | Checks-Effects-Interactions estricto en lógica de depósito. |
| Reentrada	| Non-Reentrancy Guard en todas las funciones de interacción. |
| Administración | AccessControl Jerárquico y Transferencia Segura de Admin. |
| Riesgo Operacional | Pausable Circuit Breaker (pausa de emergencia). |
| Validación | Validación de Oráculos, Frescura y Precios. |
| Abuso | Rate Limiting Temporal (retiros). |
| Eficiencia | Cada función crítica usa errores personalizados en lugar de strings para ahorrar gas. |

***

## Eventos Emitidos

| Evento | Descripción |
| :--- | :--- |
| `Deposit(token, account, amount, newBalance, depositUsd)` | Nuevo depósito. |
| `Withdraw(token, account, to, amount, newBalance, withdrawUsd)` | Retiro ejecutado. |
| `PriceFeedSet(token, feed, tokenDecimals, feedDecimals)` | Configuración de oráculo. |
| `BankCapSet(oldCap, newCap)` | Modificación de límite global. |
| `DefaultAdminAccepted(oldAdmin, newAdmin)` | Cambio de administración completado. |
| `Recalibrated(oldTotalUSD, newTotalUSD)` | Valor total del banco recalibrado.|

***

## Ejemplo de Flujo Completo

1. El admin inicializa el contrato con initialize().

2. Configura los oráculos de Chainlink para los tokens soportados (`setPriceFeedAndDecimals`).

3. Los usuarios aprueban y depositan tokens (depositToken o envío directo de ETH).

4. Los usuarios retiran dentro de los límites definidos (`withdraw`).

5. El admin puede pausar, recalibrar o actualizar la lógica (UUPS).

## Autor
Miguel Puente Desarrollador Web3, Especialista en Contratos Inteligentes

***