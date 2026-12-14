# Comment format

Write the `body` of each finding in this format. The script adds the severity, changes the type label to an emoji, and makes the first line bold. Do not write the severity or `**`.

Start the first line with one type label. Write only the parts that the template of the type shows.

| Type | Use it for | Severity |
|---|---|---|
| `issue:` | A bug: an input or state gives a wrong result | P1 or P2 |
| `suggestion:` | A better way to write code that works | P2 or P3 |
| `nitpick:` | Style or naming | P3 |
| `question:` | The fix depends on the intent of the author | P2 or P3 |

## Templates

````
issue: <the problem, in one sentence>

<the failure: input or state -> wrong result, in one sentence>

**Fix:** <one instruction>

```suggestion
<the fixed line>
```
````

For a fix in more than one place, write numbered steps after `**Fix:**`, one step for each place, with `file:line`. Write 4 steps or fewer.

````
suggestion: <one instruction>

<the reason for the change, in one sentence>

<code block>
````

````
nitpick: <the problem, in one sentence>

<code block>
````

````
question: <one question that names the two possible intents>

<what to change for each intent, in one sentence>
````

## Code blocks

- Add a code block only when the comment changes code.
- If the code replaces only one line, use a `suggestion` block, and set `line` to that line. The author can apply it with one click.
- For any other change, use a code block in the language of the file, for example `swift`, `kotlin`, `ruby`, or `ts`.

## Text

- Write in ASD-STE100 Simplified Technical English. Use the active voice and simple words. Do not use phrasal verbs.
- Write each sentence in 25 words or fewer. Write each instruction and step in 20 words or fewer, in the imperative.
- Keep code, symbol names, and file paths as they are, in backticks.
- Do not add greetings, praise, hedges, headings, or a summary.
