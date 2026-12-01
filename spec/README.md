# The models

`lean/` holds connect-zig's models in Lean 4, one Lake package whose library is `ConnectZig`.
`tla/` is where a TLA+ model goes, one folder for each model, as in the projects connect-zig
builds on. There is none yet: no part of this tree has steps that interleave.

The one model so far states the CEL syntax that `protovalidate` reads: its lexis, its grammar,
and the text of a tree. The Zig grammar in `src/protovalidate/cel/` is checked against it.

## What the model is

- `lean/ConnectZig/Cel/Lexis.lean`: the tokens of an expression, from the CEL language
  definition, "Syntax": `IDENT`, `INT_LIT`, `UINT_LIT`, `FLOAT_LIT`, `STRING_LIT`, `BYTES_LIT`,
  `ESCAPE`, `WHITESPACE`, and `COMMENT`.
- `lean/ConnectZig/Cel/Grammar.lean`: the grammar, one function for each production, from
  `Expr` down to `Primary`. It also states which doubles and which ints a literal holds.
- `lean/ConnectZig/Cel/Text.lean`: a tree as an expression with each part in brackets, which
  reads back as the same tree.
- `lean/Vectors.lean`: the program that writes `src/protovalidate/cel/cel_vectors.txt`.

The model follows the language definition, production by production. The Zig grammar reads
the same language another way: one loop for every level of binary operators, and one token
ahead. The two share no code and no structure, so an error in one shows as a difference.

The definition gives one text two readings: a number's sign is part of its literal, and `Unary`
takes a run of "-" too. The model takes cel-go's reading, which protovalidate's libraries run,
and `tools/cel_differential_check.sh` holds to protovalidate-go. One "-" before a number is the
number's sign, so "-2.5.f()" calls `f` on -2.5. A run of two or more is a run of negations of a
number with no sign, so "--9223372036854775808" is no expression.

The model and the Zig grammar can share a reading of the definition, and then they agree where
both are wrong. `tools/cel_grammar_check.sh` holds the grammar to cel-go's parser too (decision
56). Its first run found three such readings, which the model and the grammar now both fix: a
comma alone in a list or a map literal, an escape of a surrogate or past U+10FFFF, and an
escape's digits.

## What the model leaves out

`protovalidate` reads no message literal and no name that starts with ".". The model has
none, so a text that holds one has no tree in the model and in the Zig alike.

The Zig grammar refuses an expression whose parts nest more than `cel_depth_max` deep. The
model has no such limit, and no vector nests that deep.

## How the Zig grammar is held to it

`lake exe vectors --write <directory>` writes `cel_vectors.txt`: 6,671 expressions, each with
the text of its tree or "!" for a text that is no expression. The expressions are:

- every sequence of one, two, and three tokens of an alphabet of 16;
- every pair of those tokens with no space between them;
- 1,200 sequences of four to nine tokens, and 600 trees, from a fixed generator;
- 239 expressions chosen for the rules of the lexis: each escape, each prefix of a string, the
  ends of each number's range, each keyword, and each reserved word.

The unit test "the grammar reads each expression of the Lean model's vectors as the model does"
in `cel_tree_test.zig` reads each expression with the Zig grammar, at run time, and requires
the same tree's text or a problem. The compiler reads an expression with the same grammar
code, and another test requires the two trees to be equal on a corpus.

Before it writes or checks the file, the program requires the model to read the text of each
of its 600 trees back as the tree.

The file is one fixed set. `tools/lean_check.sh [seed...]` also compares the two on a set that
no run compared before. `lake exe vectors --random <seed> <count>` draws from the seed, `count`
of each kind:

- sequences of two to nine tokens with a space or nothing between two of them, from an
  alphabet of 65 that holds texts that are no token;
- sequences of four to nine tokens with spaces;
- chains of two to seven operands with an operator between two of them and no brackets, so
  the levels of the operators alone group them, and one chain in five is a conditional;
- the texts of trees of one to four parts one inside another.

`zig build cel-vectors-replay` builds the program that reads each text with the grammar the
compiler runs, and requires the model's tree, or a refusal where the model has none. With no
seed the script takes the time in seconds, and prints it, so a run that fails is run again
with its seed. A count of 2,500 gives 10,000 expressions, which the two read in 4 seconds.

## What is proved

Nothing yet. The model is a definition that Lean accepts as total: each function ends, by a
count of steps that falls. No theorem states a property of the grammar. The check above is a
comparison on 6,671 cases, and Zig's fuzzer holds two more properties on any input: a parse
depends on its text alone, and a tree's text reads back as the tree.

## Commands

- `zig build lean` builds the model and requires `cel_vectors.txt` to be what it gives.
- `zig build lean -- write` rewrites `cel_vectors.txt`.
- `tools/lean_check.sh` runs the first command, and installs the pinned Lean release when no
  `lake` is on the path. `tools/ci.sh` runs it as the check `lean`.

`lean/lean-toolchain` pins the release: Lean 4.34.0.
