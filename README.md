# Deadeye_RE4r

Attempt to use RDRII deadeye mechanism into RE4r using aimbot combined with slow-mo.

[English](#english) | [中文](#中文)

<img width="1920" height="1200" alt="Deadeye RE4R target lock and slow-mo screenshot" src="https://github.com/user-attachments/assets/0fc9989c-fbeb-47c8-8b0b-740d779e65a0" />

---

## English

**Deadeye_RE4r** is an **REFramework autorun Lua plugin** for *Resident Evil 4* (2023) designed to bring *Red Dead Redemption 2*'s Dead Eye feel into RE4R: slow motion, weak-point lock-on, and bullet steering while aiming, paired with gunplay and damage enhancements. The full script provided is `re4r_deadeye_F_target_cycle.lua`.

### Core Mechanics & Features
* **Camera Lock-On & Switching**: Hooks `chainsaw.PlayerCameraController.onCameraUpdate` and `TwirlerCameraControllerRoot`, supporting smooth pull-in (`pull_speed = 35.0` by default) or instant snapping; prioritizes the game's own `NoticePointController` aim points with a fallback to skeleton joints.
* **Enemy Profiles & Weak-Point Classification**: Includes built-in rules for `ganado`, `plaga`, `garrador` (spine plaga with front/rear exposure hints), `regenerador` (multi-plaga), and `saddler` (tentacle eyes), plus regex/enum matching and dynamic skeleton refreshes.
* **Ballistics & Gunplay Tuning**
  * **Bullet Steering**: Hooks `BulletShellGenerator` and `BulletShell` to align shell rotation and direction vectors toward the locked weak point using quaternions.
  * **Zero Spread & Fire Rate**: Zeroes `WeaponCustomManager.getRandomRadius_*` during Dead Eye and scales fire rate (`fire_rate_mult = 1.9` by default).
* **Crits, Damage & Finisher**: Hooks `WeaponCustomManager` critical rates as well as `HitController.callbackCalculateDamageByAttacker` and `callbackCheckCritical`, scoped to Leon attacking enemies (`damage_mult = 5.5` by default); adds optional one-tap floors, full-HP pre-chipping, and delayed finishers (`finish_regulars`) for standard Ganados/Plagas.
* **Modes & Debug UI**: Supports `Infinite`, `Burst 5 s`, and `Burst 15 s` timers with a pulsing pre-exit warning, plus an ImGui panel with sliders, counters, and joint/HitPoint dump buttons.

### Controls
| Key | Action |
| :--- | :--- |
| **Hold RMB** | Vanilla aiming (Dead Eye inactive) |
| **Hold RMB + Caps Lock** | Arm / exit Dead Eye (releasing RMB exits and resets re-arm state) |
| **F** | Cycle lock to the next eligible enemy during Dead Eye |
| **X** | Cycle weak points on the currently locked enemy |
| **V** | Cycle shootout mode (`Infinite` / `Burst 5 s` / `Burst 15 s`) |
| **LMB** | Fire normally |

### Engineering Notes & Caveats
* **Diagnostic-Heavy**: Keeps `dump_object`, `dump_hitpoint`, `diagnose_targets`, and throttled logging for reverse-engineering and tuning, with `debug_ui = true` by default and multi-hook surface area that can break across game patches.
* **High Gameplay Disruption**: Forced crits, stacked multipliers, bullet steering, and finishers heavily alter combat pacing and resource tension, making it best suited for sandbox testing or specific weak-point/boss experiments.

---
<img width="1920" height="1200" alt="20D1A8~1" src="https://github.com/user-attachments/assets/fb84cc9d-1dbd-4924-a7a5-8e3f37f78f23" />

## 中文

**Deadeye_RE4r** 是一个面向《生化危机 4 重制版》（RE4R）的 **REFramework autorun Lua 插件**，核心思路是把《荒野大镖客：救赎 2》的“死亡之眼（Dead Eye）”手感搬进游戏：在瞄准状态下开启子弹时间、弱点锁定与弹道修正，并附带火力与伤害强化。目前提供的完整脚本为 `re4r_deadeye_F_target_cycle.lua`。

### 核心机制与功能
* **镜头锁定与切换**：Hook `chainsaw.PlayerCameraController.onCameraUpdate` 与 `TwirlerCameraControllerRoot`，支持平滑拉近（默认 `pull_speed = 35.0`）或瞬 Snap；优先读取游戏自身的 `NoticePointController` 弱点并回退到骨骼节点。
* **敌人画像与弱点分类**：内置 `ganado`、`plaga`、`garrador`（背部脊椎寄生体，带前后朝向提示）、`regenerador`（多寄生体）、`saddler`（触手眼）等规则，并支持正则/枚举匹配与动态骨骼刷新。
* **弹道与手感修正**
  * **子弹偏转**：Hook `BulletShellGenerator` 与 `BulletShell`，用四元数将弹壳朝向与方向向量对齐到锁定弱点。
  * **零散布与射速**：Dead Eye 期间将 `WeaponCustomManager.getRandomRadius_*` 压为 `0`，并按倍率调整射速（默认 `fire_rate_mult = 1.9`）。
* **暴击、增伤与补刀**：Hook `WeaponCustomManager` 暴击率及 `HitController.callbackCalculateDamageByAttacker` / `callbackCheckCritical`，仅对里昂攻击敌人生效（默认 `damage_mult = 5.5`）；对常规 Ganado/Plaga 提供可选秒杀阈值、满血预扣与延迟补刀（`finish_regulars`）。
* **模式与调试界面**：支持 `Infinite`、`Burst 5 s`、`Burst 15 s` 三档倒计时与临近结束闪烁提示，并在 ImGui 中提供参数滑块、统计计数与骨骼/血量 Dump 按钮。

### 快捷操作
| 按键 | 作用 |
| :--- | :--- |
| **按住 RMB** | 原版瞄准（Dead Eye 未激活） |
| **按住 RMB + Caps Lock** | 激活/退出 Dead Eye（松开 RMB 退出并重置待重新武装状态） |
| **F** | Dead Eye 期间切换到下一个符合条件的敌人 |
| **X** | 锁定时在当前敌人的多个弱点间循环 |
| **V** | 切换决斗模式（`Infinite` / `Burst 5 s` / `Burst 15 s`） |
| **LMB** | 正常开火 |

### 工程特点与注意点
* **偏实验/诊断向**：脚本里保留了大量 `dump_object`、`dump_hitpoint`、`diagnose_targets` 与日志节流输出，适合逆向调参，但默认 `debug_ui = true` 且多层 Hook 较重，版本更新后需留意游戏类/方法签名变化。
* **单机体验破坏性高**：强制暴击、倍率叠加、子弹转向与补刀会显著改变原有战斗节奏与资源博弈，更适合娱乐测试或特定 Boss/弱点验证。
