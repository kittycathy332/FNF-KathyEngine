# Friday Night Funkin' - Kathy Engine

> **⚠️ NOTICE ⚠️**
>
> The original account [kittycathy233](https://github.com/kittycathy233) is no longer accessible and cannot be recovered. This repository is temporarily maintained and updated by [kittycathy114](https://github.com/kittycathy114), with future plans to be determined.\
> [kittycathy233](https://github.com/kittycathy233) has now reincarnated as [kittycathy332](https://github.com/kittycathy332)!

![Psych Engine Mobile Logo](docs/img/KathyEngineLogoTweak.png)

Based on **Psych Engine Mobile** (commit [`d5f4522`](https://github.com/kittycathy114/FNF-KathyEngine/commit/d5f452261faa32cf71b00ba6f7908d134e7e8c8e)), this engine integrates inspiration from [Funk Archive](https://gamebanana.com/mods/496238) and features tailored for [Blue Archive](https://en.wikipedia.org/wiki/Blue_Archive) players, including a user-friendly UI and enhancements from other Psych Engine branches(i think).

> PsychEngine originally used in the [Mind Games Mod](https://gamebanana.com/mods/301107), designed to fix vanilla issues while preserving casual gameplay. Aimed at providing an accessible alternative for new developers.

***

## 🔧 Customization

To disable features like *Lua Scripts* or *Video Cutscenes*:

1. Open `Project.xml`
2. Locate target variables (e.g., `VIDEOS_ALLOWED`, `LUA_ALLOWED`)
3. **Delete line** or **comment it out** using XML syntax:\
   `<!-- YOUR_LINE_HERE -->`

***

## 📚 Softcoding (.lua/.hx)

As same as [Psych Engine](https://github.com/ShadowMario/FNF-PsychEngine)
Refer to official documentation:
[Psych Engine Lua Scripting Wiki](https://shadowmario.github.io/psychengine.lua)

***

## ✨ Features

To be updated...\
[Psych Engine Features](https://github.com/ShadowMario/FNF-PsychEngine)

***

## 💖 Credits

### Kathy Team

| Role         | Contributor                                                                                                               |
| ------------ | ------------------------------------------------------------------------------------------------------------------------- |
| Project Lead | [kittycathy332](https://github.com/kittycathy332) (original account: [kittycathy233](https://github.com/kittycathy233)) |

### Special Thanks

- Engines:  
  **[NovaFlare Engine](https://github.com/NovaFlare-Engine-Concentration/FNF-NovaFlare-Engine)**・
  **[JS Engine](https://github.com/JordanSantiagoYT/FNF-JS-Engine)**・
  **[Seiun Engine](https://github.com/mohong2/FNF-SeiunEngine)**・
  [another PsychEngine Mobile Project](https://github.com/BrenninhoTools/FNF-PsychEngine-Mobile)・
  [Slush Engine](https://github.com/Slushi-Github/Slushi-Engine)・
  [OS Engine](https://github.com/notweuz/FNF-OSEngine)・
  [Kade Engine](https://github.com/KadeArchive/Kade-Engine)
- Trickal: Revive :\
  [KR](https://trickcal.com/)・
  [CN](https://game.bilibili.com/trickcal/)
- Blue Archive:\
  [JP](https://bluearchive.jp/)・
  [Global](https://bluearchive.nexon.com/)・
  [CN](https://bluearchive-cn.com/)
- Tools:\
  [Kimi (AI)](https://kimi.moonshot.cn/)・
  [DeepSeek (AI)](https://www.deepseek.com/)・
  [CodeBuddy (IDE & AI)](https://www.codebuddy.ai/)

***

### Third-Party Code / 第三方代码

- **MIDI / SoundFont 合成（SF2）**\
  `source/backend/soundfont/` 下的代码是 **[spessasynth_core](https://github.com/spessasus/spessasynth_core) 4.4.12**
  的 Haxe 移植与改写版本（SF2 解析、生成器合并、采样声部、音量/调制包络、低通滤波等）。
  上游版权归原作者 **spessasus** 所有，以 **Apache License 2.0** 授权；
  本项目中的移植版本同样以 Apache License 2.0 提供。
  上游源文件对应关系见各 `.hx` 文件头部注释。
  > The code under `source/backend/soundfont/` is a Haxe port of
  > [spessasynth_core](https://github.com/spessasus/spessasynth_core) 4.4.12
  > (Copyright (c) spessasus), licensed under the Apache License 2.0.

### Psych Engine Mobile Team

| Role             | Contributor |
| ---------------- | ----------- |
| Head Porter      | Homura      |
| Assistant Porter | Karim       |
| Project Helper   | Moxie       |

### Core Psych Engine Team

| Role                 | Contributor  |
| -------------------- | ------------ |
| Lead Developer       | Shadow Mario |
| Lead Artist/Animator | Riveren      |

#### Extended Thanks

- bbpanzu (Ex-Programmer)
- crowplexus (HScript Iris, Input System v3)
- Kamizeta (Mascot Designer)
- MaxNeton (Loading Screen Art)
- Keoiki (Note Splash Animations)
- SqirraRNG (Crash Handler)
- EliteMasterEric (Shaders)
- MAJigsaw77 (MP4 Video Loader)
- iFlicky (Music/SFX)
- KadeDev (Chart Editor Fixes)
- superpowers04 (LUA JIT)
- CheemsAndFriends (FlxAnimate)
- Ezhalt (Mascot Jingle)
- MaliciousBunny (Final Update Video)

***

> PsychEngine by **ShadowMario**・Funkin' by **ninjamuffin99**

