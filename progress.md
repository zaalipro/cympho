- **Judge (Claude Opus, high; `task-5.11-judge-opus.md`): Fix first, tests only.** In the round: C1 (as a NEW test;
  the reviewers' edit of the brief's own goal-move test would lose its released-row case), C2, C5; out: C3 (the
  wrong version only restores the pre-5.11 release in a corner; 54 lines of hand-driven controller test) and C4
  (the row can only be built with `Repo.update_all`). Nothing changes in `lib/`. Rulings:
  - astra I1 (a same-agent checkout and release between the first read and the lock is still blocked): RECORDED
    LIMIT, D73's rule; words: "The lock-time check uses Task 5.5's rule (D73): a todo row with the same agent and no
    checkout counts as this session's own. If the same agent's checkout is taken and released again between the
    first read and the lock, the code cannot tell; the task is blocked. Its four newest runs had all failed when
    they were read (the streak is read before the lock, D78 limit 8)."
  - astra I3 (a provider-failing primary with a no-output fallback never blocks): RECORDED LIMIT and a CARRY to
    Part 4 Task 4.4's review (the run limits must end such a run); words: "A goal task whose primary profile fails
    at the provider and whose fallback returns no usable output is never blocked by the four-failures rule, because
    the primary's provider row is always among the newest four. It is released and retried as before this task
    until Part 4's run limits end the run."
  - the planning task (astra I2): the OWNER decides; the task need not change first. Options the judge lists: (a)
    leave as built (about every 15 minutes one session of two attempts and three comments, then blocked again,
    until Part 4's limits or the 200-comment rotation); (b) the planner leaves such a block alone (a marker and a
    small task in `backlog_planner.ex`; the run then stops planning); (c) exempt the planning task from the rule (a
    tighter loop: not advisable); (d) carry to Part 4 (a planning task blocked this way stops the run with a
    reason).
  - D04, the detach, `:ok = Fake.release`, the ETS read: not defects. The first-read loose-owner arm has no test
    (recorded). No overengineering to cut; nothing missed by the reviewers. Not checked by the judge: whether a
    wake already pending on the task can revive it once blocked (the orchestrator read: a blocked task is a
    dispatch candidate only with a pending wake of the reasons "escalation_from_subordinate" or
    "issue_children_completed", `dispatcher.ex:111-115, 2315-2321`).
- Ruling of the orchestrator: the round is the judge's list. `task-5.11-scratch/round1.py`,
  `task-5.11-round1-brief.md` (four items; verified by script: the brief's blocks applied to
  `task-5.11-round1-before/` give `task-5.11-round1-final/` byte for byte), +37 −5, format clean, 119/0 twice
  (`round5-final.out`).
