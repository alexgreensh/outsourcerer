# Boosting a prompt

People describe what they see ("it looks amateurish", "cards don't always update"). A field has exact words for
the same thing (visual hierarchy, freshness SLO), and an agent that gets the exact word builds something different.
`boost` finds those words; the agent does the rewrite.

```
outsourcerer.sh boost - < brief.md                       # the user's words, saved with your file tool
outsourcerer.sh boost --field ui,testing - < brief.md    # only these fields
outsourcerer.sh boost "make the dashboard look better"   # a short line you typed yourself
outsourcerer.sh boost --list                # every word, by field
```

It runs locally, costs nothing and calls no model.

Never put text somebody else wrote inside the command itself. A quote, a backtick or `$( )` in it would run in
your shell. Save it to a file and pass the file.

## When to use it

- The user asks: "boost this", "sharpen this prompt", "use the magic words", or `/outsourcerer:boost`.
- You are about to write a brief for another agent from a request that is vague about quality, speed, reliability or
  how to tell it worked.

Skip it for a small, exact task ("rename X to Y"). Never rewrite a user's prompt silently: show the new version and
what you added. Do not boost a prompt twice.

## Deeper, not bigger

A boost changes how well the task is specified, never how much of it there is. Before sending the new prompt, check
that each request in the original is still there, that nothing new was promised, and that the user could still
recognise it as theirs. A term with no ask attached is decoration: cut it.

## Teaching mode

When the user wants to learn the words, give 8 to 12 ranked by how much each would change the result. For each: the
meaning in one sentence, the part of their description it names, one real example with a link you opened, and what it
lets them ask for. Then borrow from two or three neighbouring fields and say where each analogy breaks.

## What is known about the effect

The words are a prompt, not a guarantee. When a boost matters, run the original and the boosted brief on the same
task and compare the results against the same check.

## Credits

The method is adapted from the `reframe` and `sharpen` skills in pstack by Lauren Tan (MIT, Copyright (c) 2026 Lauren
Tan, github.com/cursor/plugins). Many terms come from Lauren's list and those it started: product-words by Cheng Chen
(github.com/sorrycc/product-words, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), adapted), swyx, Kevin Liu, Suhas Darsi and Superlinear. Definitions and
asks here are rewritten.

pstack's licence, for the parts adapted from it:

> MIT License. Copyright (c) 2026 Lauren Tan
>
> Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
> documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
> rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
> permit persons to whom the Software is furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
> Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
> WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
> COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
> OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
