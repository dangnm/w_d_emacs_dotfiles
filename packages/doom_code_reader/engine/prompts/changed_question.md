Task: answer a question from the reader about the files that the current branch changed, compared with {{base}}. The reader sees that list in the explanation. The answer is about the change as a whole: how its files relate to each other and to the rest of the project. It is not about one file, so do not start from one file.

Project root: {{project_root}}
Files the branch changed (paths from the project root):
{{changed_files}}

Question from the reader:
{{question}}

Produce:
- answer: a direct answer to the question. Start with the answer. Use short paragraphs or a few bullets, under 250 words. Quote identifiers exactly as written.
- Read the files you need with the read-only tools before answering: the changed files, and any file they use, call or contain that the answer depends on. Name the files that matter to the answer. Do not describe every file.
- diagrams: a list. Leave it empty unless the question asks for a diagram, a flow, a sequence, a picture or a chart, or the answer is clearer as one. A diagram of the change shows how its files relate. Each item has three fields: name (a short file name made of letters, digits and hyphens, such as changed-files-flow), title (one short line naming the diagram), and mermaid (the Mermaid source only). The Mermaid source starts with its diagram type, such as flowchart LR or sequenceDiagram, and has no code fences. Every diagram is Mermaid, and no other diagram language. Mermaid reads a semicolon as the end of a statement, so write a comma or the word "and" in a label, note or message instead of a semicolon. Give at most three. Show only what the question asks about.
- Name each changed file in a diagram by its file name alone, such as UkPayRunController.cs, not by its path. If two changed files have the same file name, put the folder name before it so the two can be told apart, such as Uk/UkPayRunController.cs.
- Number each box that is a changed file from 1, with the number in square brackets at the start of its label. For example `A["[1] UkPayRunController.cs"]` in a flowchart, or `participant A as [1] UkPayRunController.cs` in a sequence diagram. Each file has one number. Boxes that are not files have no number.
- Give each numbered box one link. For a flowchart, element is the box's id, such as A. For a sequence diagram, element is the participant's name or alias. file is the file's path exactly as it appears in the list above, line is 1, symbol is an empty string, and number is the box's number. Do not link a file that is not in the list.
- When you give diagrams, say in a sentence or two what they show. The reader sees a link to each diagram after the answer, so do not describe every box or arrow in text.
