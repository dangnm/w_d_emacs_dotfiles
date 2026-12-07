Task: answer a question from the reader about lines {{target_start}}-{{target_end}} of a source file. The reader has already seen the explanation of this file, so the answer should add to it, not repeat it.

File: {{file}}
Language: {{language}}
Project root: {{project_root}}
Target lines: {{target_start}}-{{target_end}}
Snapshot shows lines {{window_start}}-{{window_end}} of {{total_lines}}.{{truncated_note}}

Question from the reader:
{{question}}

Produce:
- answer: a direct answer to the question, about the target lines. Start with the answer. Use short paragraphs or a few bullets, under 250 words. Quote identifiers exactly as written.
- If the answer depends on code outside the snapshot (another file, a constant, a method defined elsewhere), read it with the read-only tools before answering, and name the file you read. If the question is not about this code, say so in one sentence.
- diagrams: a list. Leave it empty unless the question asks for a diagram, a sequence, a flow, a picture or a chart of this code, or the answer is clearer as one. Each item has three fields: name (a short file name made of letters, digits and hyphens, such as checkout-sequence), title (one short line naming the diagram), and mermaid (the Mermaid source only). The Mermaid source starts with its diagram type, such as sequenceDiagram or flowchart TD, and has no code fences. Every diagram is Mermaid, and no other diagram language. Give at most three. Use identifiers exactly as written in the code, and show only what the question asks about. If a diagram needs code outside the snapshot, read that code first.
- When you give diagrams, say in a sentence or two what they show. The reader sees a link to each diagram after the answer, so do not describe every box or arrow in text.

<source file="{{file}}">
{{snippet}}
</source>
