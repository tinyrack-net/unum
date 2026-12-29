Skills contain Markdown instructions and relative supporting text files, not executable programs. Never embed binaries or credentials. System skills are read-only. Updates require the current revision. A conflict invalidates a stale revision.

<!-- requires: skill_list -->
skill_list includes revisions.

<!-- requires: skill_tree -->
skill_tree lists paths and revision.

<!-- requires: skill_read -->
skill_read returns SKILL.md or one relative file.

<!-- requires: skill_write -->
skill_write writes a description and body or one supporting text document, subject to creation and update permissions.

<!-- requires: skill_edit -->
skill_edit replaces exactly one occurrence.

<!-- requires: skill_move -->
skill_move renames a supporting file.

<!-- requires: skill_delete -->
skill_delete without a file deletes the entire skill. Only on explicit request.
