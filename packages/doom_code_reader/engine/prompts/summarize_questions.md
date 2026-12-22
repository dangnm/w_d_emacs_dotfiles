Task: write one question and one answer that replace {{count}} questions a reader asked about {{scope}} of a source file. The reader will see only what you write, and the questions and answers below will be deleted, so the summary must keep everything in them that is still useful.

File: {{file}}
Language: {{language}}
Scope: {{scope}}
Number of questions: {{count}}

The explanation of this code, as the reader has it:
{{explanation}}

The questions and their answers, oldest first. Each answer is the text the reader saw, without its diagram links:
{{questions}}

Produce:
- question: one line that asks, in one sentence, what all the questions asked together. Use the reader's words where they fit, and quote identifiers exactly as written. Under 40 words.
- answer: one answer that covers the points of every answer above. Start with the direct answer. Keep every distinct fact, number, identifier, file name, line number, condition, caveat and recommendation. Remove only what is said more than once, and a point that a later answer corrected. Group related points under short bullet points or short paragraphs, with a bold lead-in for each group when that helps. Use only what is written above: do not search the project, do not use any tool to read code, and do not add a fact that the answers do not give. If two answers disagree, say so and give both.
