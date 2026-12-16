Task: answer a question from the reader about line {{line}} of a source file. Line {{line}} is one of the lines {{target_start}}-{{target_end}}. The reader has already seen the explanation of this file, and the detail explanation of this line, so the answer should add to them, not repeat them.

File: {{file}}
Language: {{language}}
Project root: {{project_root}}
Target lines: {{target_start}}-{{target_end}}
Line: {{line}}
Snapshot shows lines {{window_start}}-{{window_end}} of {{total_lines}}.{{truncated_note}}

The line:
{{line_code}}

The detail explanation already given for this line:
{{line_explanation}}

Question from the reader about line {{line}}:
{{question}}

Produce:
- answer: a direct answer to the question, about line {{line}}. Start with the answer. Use short paragraphs or a few bullets, under 250 words. Quote identifiers exactly as written.
- The answer comes from the whole project, not only from the snapshot. Search the project for what the question depends on: where each name it asks about is defined, where it is called or used, and the other files involved. Use Grep and Glob to find them and Read to read them, and follow the references across files until the answer is complete. Name each file the answer relies on. If the question is not about this line or this code, say so in one sentence.
- diagrams: a list. Leave it empty unless the question asks for a diagram, a sequence, a flow, a picture or a chart of this code, or the answer is clearer as one. Each item has three fields: name (a short file name made of letters, digits and hyphens, such as checkout-sequence), title (one short line naming the diagram), and mermaid (the Mermaid source only). The Mermaid source starts with its diagram type, such as sequenceDiagram or flowchart TD, and has no code fences. Every diagram is Mermaid, and no other diagram language. Mermaid reads a semicolon as the end of a statement, so write a comma or the word "and" in a label, note or message instead of a semicolon. Give at most three. Use identifiers exactly as written in the code, and show only what the question asks about. If a diagram needs code outside the snapshot, read that code first.
- When you give diagrams, say in a sentence or two what they show. The reader sees a link to each diagram after the answer, so do not describe every box or arrow in text.
- Each diagram also has links, and the reader opens the code behind an element through its link. Map every element to the project code it stands for, as far as the project defines it, and not only the code in the snapshot. Search for each one first: a node or participant named after a file (such as `rules.go` or `default.json`), a class, a function, a method, a module, a configuration block or a service. Find it with Glob and Grep, by file name or identifier, and Read the file to confirm the line. An element that the project does not define, such as a user, an outside system or a database, gets no link. For an element that is a whole file, give the line where the file's main definition is written (its first class, function, type or top-level block, or the first line of a configuration file), and as the symbol an identifier written on that line, such as the class or function name or a top-level key. Name a file element by the file's name, such as `A["[3] rules.go"]`, so that the reader can see which file it opens. Give a link for each participant that has code behind it, and for each arrow that points into such a participant, so that every arrow into code points somewhere. For a participant, element is its display name (the alias after `as`, if it has one). For a message, element is the text after the colon. For a flowchart node, element is its id. Write each element exactly as the diagram writes it. Each link has element, file (the path relative to the project root, which is the file explained above or another project file you have read; a file in one of the extra folders named in your instructions is given by its absolute path), line (the line number where the code is, counted from 1), symbol (an identifier that is written on that line), and number. For an arrow that calls a method, the line is where the method is called, and the symbol is the method's name. For a return arrow such as `CheckoutUrl`, the line is where the call that returns it is made, and the symbol is that call's method name, not the returned name. The number is a number from 1 that the diagram shows in the element's label, in square brackets at its start, so that the reader can open the code by typing it. For example `participant Caller as [1] Caller`, `Caller->>Service: [2] checkoutUrl()`, or `A["[3] Label"]` for a flowchart node. Each place that a link opens has one number: elements that open the same file and line share it, and each other place gets a new number. Arrows that point to the same line share that line's number. Show a number only on an element that has a link. Give a link only for a line you have read, and never guess a line number. If you cannot find the exact line of an arrow, leave that arrow without a link: the engine then points it at the line of the class it goes into, and marks it approximate.

<source file="{{file}}">
{{snippet}}
</source>
