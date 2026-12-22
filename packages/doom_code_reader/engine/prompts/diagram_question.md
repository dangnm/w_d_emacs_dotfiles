Task: answer a question about one diagram of an explanation. The diagram is about lines {{target_start}}-{{target_end}} of a source file. The reader has already seen the explanation and the diagram. Answer in text only, and do not change the diagram.

File: {{file}}
Language: {{language}}
Project root: {{project_root}}
Target lines: {{target_start}}-{{target_end}}
Snapshot shows lines {{window_start}}-{{window_end}} of {{total_lines}}.{{truncated_note}}

The reader asks:
{{question}}

The diagram now (Mermaid source, where the labels in square brackets are numbers that open code):
{{diagram_source}}

Its code links now (number, element, file and line):
{{diagram_links}}

{{siblings}}
Produce:
- answer: the answer to the question, in plain text, in a few short paragraphs. Base it on the diagram and the source. If the diagram does not show the answer, say so, and say what the code does instead.
- diagrams: an empty list. Do not draw a diagram in this answer.

<source file="{{file}}">
{{snippet}}
</source>
