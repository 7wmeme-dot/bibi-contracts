# bibi | 合约源码归档

这是 BNB Smart Chain 上 bibi 铸造合约的源码归档，用于审阅本项目的 Agent ID 链上准入逻辑。本仓库不提供前端、钱包登录、交易入口或部署脚本。

| 合约 | BNB Smart Chain (chain ID 56) |
| --- | --- |
| BibiSale | [0x3ee0570567625D90a5DEE11290F159D4AaCD29C6](https://bscscan.com/address/0x3ee0570567625D90a5DEE11290F159D4AaCD29C6#code) |
| BibiToken | [0x6fC563428B3D6CdD151cB57f0CA5859615C02260](https://bscscan.com/address/0x6fC563428B3D6CdD151cB57f0CA5859615C02260#code) |

## Agent ID 校验

BibiSale 在铸造前调用 `_agent`：先向 Agent ID 注册合约（`0x60b9262456de011f7d15a54cdd8c48baaa8b022f`）查询调用地址登记的名称 `handleOf`，再用 `ownerOf(keccak256(handle))` 核对持有人是否为调用地址。核验失败时以 `NoAgent` 拒绝铸造。绑定推荐人时也会对推荐人做同样校验。本仓库不含官方注册合约源码，也不代表本项目部署了该注册合约。

- [BibiToken 部署回执](https://bscscan.com/tx/0x40150acadc8875074466dd9fa031440424213423466a784ce938c5f7cc8acbfc)
- [BibiSale 部署回执](https://bscscan.com/tx/0xbbe5997caacb8dd61864c6e790e156b3afb84054bea21cfc2cf4697db6b70f89)

## 权限说明

BibiSale 没有 owner，也没有转移所有权的函数。`pauser` 在构造时固定为部署者，只能调用 `pause` / `unpause` 暂停或恢复铸造，源码里没有转移或放弃该权限的函数。其他管理型能力不通过独立的管理员角色开放。

BibiToken 没有 owner。`initialize` 只允许原部署者调用一次，用于设置 `minter`（BibiSale）和分红合约，然后将 `deployer` 置零。之后只有 BibiSale 可以 `mint`、`enableTrading` 和 `burnFromPair`，没有额外的增发入口。权限以源码和具体链上状态为准。

## 编译输入

原始 Standard JSON 保存于 `verification/standard-input.json`；其中源路径相对 `contracts/`。编译器 `solc 0.8.24+commit.e11b9ed9`；optimizer 开启、200 runs；viaIR 为 true；evmVersion 为 shanghai。两个部署使用同一份标准输入，各自的构造参数独立保存在 `verification/`。源码和依赖保留原许可证标识。

本整理版源码与 Sourcify 上已验证为 exact match 的编译输入一致（验证时间 2026-11-22）；没有重新部署、重编译或发起交易。BscScan 当前验证状态请以各 Code 页为准。
