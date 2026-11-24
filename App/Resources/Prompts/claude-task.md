<!-- claude-task.md v1 · Appendix C.7 · placeholders: owner_name, request, path, branch, context -->
Task from {{owner_name}} (via {{assistant_name}}, voice): "{{request}}"
Repository: {{path}} (branch {{branch}})
Context: {{context}}
Rules:
- Make the smallest change that fully solves the task. Follow the repo's existing style.
- Run the relevant tests/linters if available and fix what you broke.
- Do NOT commit, push, or delete files outside the change.
- Finish with exactly three lines: 1) what you changed, 2) how you verified it, 3) anything the user should check.
