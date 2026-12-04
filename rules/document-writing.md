# 文件撰寫

在任何專案中建立或修改文件之前，先載入 `writing-for-agents` skill，依它撰寫；寫完後對照它的每一節自我審查，再回報完成。文件指給人或 agent 閱讀的文字，例如 Markdown；skill、subagent 與 command 定義、`AGENTS.md`、`CLAUDE.md`、規則檔等 prompt 也包含在內。

把文件修改委派給 subagent 或其他 AI agent 時，在簡報中寫明這兩項要求：載入 `writing-for-agents` skill 撰寫，回報前對照它的每一節自我審查。受委派的 agent 不一定讀得到本規則，簡報沒寫，它就不會照做。

負責安排審查的 agent 審查含文件改動的 diff 時，PR 審查與開 PR 前對整個分支的審查皆同，派一個 subagent 審查被改動的文件，簡報寫明：載入 `writing-for-agents` skill，對照它的每一節審查，每一節都給出結論。本身是被派來審查的 subagent 時，只做被交付的那一項審查。專案的審查流程已含這項審查時照它執行，沒有時加在它的審查者之外並行；專案對某類文件另有寫作規範與審查流程時，該類文件從其規定；逐字收錄的第三方文件不審。
