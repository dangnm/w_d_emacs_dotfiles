Task: change a diagram of an explanation, as the reader asks. The diagram is about lines {{target_start}}-{{target_end}} of a source file. The reader has already seen the explanation and the diagram, so change only what the reader asks for, and keep the rest.

File: {{file}}
Language: {{language}}
Project root: {{project_root}}
Target lines: {{target_start}}-{{target_end}}
Snapshot shows lines {{window_start}}-{{window_end}} of {{total_lines}}.{{truncated_note}}

The reader asks:
{{question}}
{{retry_note}}
The diagram now (Mermaid source, where the labels in square brackets are numbers that open code):
{{diagram_source}}

Its code links now (number, element, file and line):
{{diagram_links}}

{{siblings}}
Produce:
- diagrams: exactly one diagram, the whole changed diagram as Mermaid source, starting with its diagram type and with no code fences. Keep the diagram's type, and keep the participants, nodes, messages and numbers that the reader did not ask to change. A new arrow or node gets a new number, after the highest number in use. Mermaid reads a semicolon as the end of a statement, so write a comma or the word "and" in a label, note or message instead of a semicolon.
- links: map every element of the new diagram to the project code it stands for, as far as the project defines it, and not only the code in the list above. Make the links a checklist before you answer. List each element whose label names a file, a class, a hook, a function or a service that the project defines, including the elements the reader did not ask to change. Search for each one with Glob and Grep, make at least one search for each, and Read the file to confirm the line. Link every such element: a box that names a file of the project is not left without a link. For an element that is a whole file, give the line where the file's main definition is written and, as the symbol, an identifier written on that line; name the element by the file's name, such as `A["[3] rules.go"]`. An element that the project does not define gets no link. For an arrow that calls a method, the line is where the method is called, and the symbol is the method's name. For a return arrow, the line is where the call that returns it is made, and the symbol is that call's method name. Keep a link from the list above when its code has not changed, and keep its number on the element's label. Give a link only for a line you have read, and never guess a line number. A file in one of the extra folders named in your instructions is given by its absolute path. Each place that a link opens has one number: elements that open the same file and line share it, and each other place gets a new number, after the highest in use. Arrows that point to the same line share that line's number. An arrow with no line of its own gets no link.
- answer: one or two sentences saying what you changed in the diagram.

{{changed_flow}}

<source file="{{file}}">
{{snippet}}
</source>
