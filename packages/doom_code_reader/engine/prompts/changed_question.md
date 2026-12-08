Task: answer a question from the reader about the files that the current branch changed, compared with {{base}}. The reader sees that list in the explanation. The answer is about the change as a whole: how its files relate to each other and to the rest of the project. It is not about one file, so do not start from one file.

Project root: {{project_root}}
Files the branch changed (paths from the project root):
{{changed_files}}

Question from the reader:
{{question}}

Produce:
- answer: a direct answer to the question. Start with the answer. Use short paragraphs or a few bullets, under 250 words. Quote identifiers exactly as written.
- Read the files you need with the read-only tools before answering: the changed files, and any file they use, call or contain that the answer depends on. Name the files that matter to the answer. Do not describe every file.
- diagrams: a list. Leave it empty unless the question asks for a diagram, a flow, a sequence, a picture or a chart, or the answer is clearer as one. A diagram of the change shows how its files relate, with each file named as it is in the list above. Each item has three fields: name (a short file name made of letters, digits and hyphens, such as changed-files-flow), title (one short line naming the diagram), and mermaid (the Mermaid source only). The Mermaid source starts with its diagram type, such as flowchart TD or sequenceDiagram, and has no code fences. Every diagram is Mermaid, and no other diagram language. Give at most three. Show only what the question asks about.
- Give each diagram an empty links list. The reader does not need code links for these diagrams.
- When you give diagrams, say in a sentence or two what they show. The reader sees a link to each diagram after the answer, so do not describe every box or arrow in text.
