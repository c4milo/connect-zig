// The reference of the CEL grammar's differential check: cel-go's parser, with its default
// options and no macros, so that a call such as `a.all(x, p)` stays a call, as the grammar of
// src/protovalidate/cel reads it.
//
// Usage: reference <file>
//
// A line of the file is an expression. An octet that is not printable ASCII, and "%", is "%"
// and two hexadecimal digits. The program prints one line for each expression: the tree's form
// that tools/cel_grammar/runner.zig prints too, or "!" and cel-go's first error.
package main

import (
	"bufio"
	"encoding/hex"
	"fmt"
	"math"
	"os"
	"strconv"
	"strings"
	"unicode"

	"cel.dev/cel-go/common"
	"cel.dev/cel-go/common/ast"
	"cel.dev/cel-go/common/operators"
	"cel.dev/cel-go/common/types"
	"cel.dev/cel-go/common/types/ref"
	"cel.dev/cel-go/parser"
)

// The text each operator's call writes in the form, as runner.zig writes the grammar's.
var operatorText = map[string]string{
	operators.Conditional: "?:", operators.LogicalAnd: "&&", operators.LogicalOr: "||",
	operators.LogicalNot: "!", operators.Negate: "-", operators.Index: "[]", operators.In: "in",
	operators.Equals: "==", operators.NotEquals: "!=", operators.Less: "<", operators.LessEquals: "<=",
	operators.Greater: ">", operators.GreaterEquals: ">=", operators.Add: "+", operators.Subtract: "-",
	operators.Multiply: "*", operators.Divide: "/", operators.Modulo: "%",
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}

// decoded is the octets a line of the file states.
func decoded(line string) (string, error) {
	var out strings.Builder
	for at := 0; at < len(line); at++ {
		if line[at] != '%' {
			out.WriteByte(line[at])
			continue
		}
		if at+2 >= len(line) {
			return "", fmt.Errorf("a %% with no two digits after it: %q", line)
		}
		octet, err := strconv.ParseUint(line[at+1:at+3], 16, 8)
		if err != nil {
			return "", err
		}
		out.WriteByte(byte(octet))
		at += 2
	}
	return out.String(), nil
}

func literal(value ref.Val, out *strings.Builder) {
	switch v := value.(type) {
	case types.Int:
		fmt.Fprintf(out, "i%d", int64(v))
	case types.Uint:
		fmt.Fprintf(out, "u%d", uint64(v))
	case types.Double:
		fmt.Fprintf(out, "d%016x", math.Float64bits(float64(v)))
	case types.Bool:
		fmt.Fprintf(out, "%t", bool(v))
	case types.String:
		out.WriteString("s:" + hex.EncodeToString([]byte(string(v))))
	case types.Bytes:
		out.WriteString("b:" + hex.EncodeToString([]byte(v)))
	case types.Null:
		out.WriteString("null")
	default:
		fmt.Fprintf(out, "(literal %T)", value)
	}
}

// parts writes `(<head> <part>...)`.
func parts(head string, each []ast.Expr, out *strings.Builder) {
	out.WriteString("(" + head)
	for _, part := range each {
		out.WriteString(" ")
		form(part, out)
	}
	out.WriteString(")")
}

// chain writes each operand of the chain of the operator `function` that `e` heads, in order.
func chain(e ast.Expr, function string, out *strings.Builder) {
	if e.Kind() == ast.CallKind && e.AsCall().FunctionName() == function && !e.AsCall().IsMemberFunction() {
		for _, argument := range e.AsCall().Args() {
			chain(argument, function, out)
		}
		return
	}
	out.WriteString(" ")
	form(e, out)
}

func call(c ast.CallExpr, out *strings.Builder) {
	function := c.FunctionName()
	if text, known := operatorText[function]; known && !c.IsMemberFunction() {
		if function == operators.LogicalAnd || function == operators.LogicalOr {
			out.WriteString("(" + text)
			for _, argument := range c.Args() {
				chain(argument, function, out)
			}
			out.WriteString(")")
			return
		}
		parts(text, c.Args(), out)
		return
	}
	out.WriteString("(call " + function + " ")
	if c.IsMemberFunction() {
		form(c.Target(), out)
	} else {
		out.WriteString("_")
	}
	for _, argument := range c.Args() {
		out.WriteString(" ")
		form(argument, out)
	}
	out.WriteString(")")
}

func entries(m ast.MapExpr, out *strings.Builder) {
	out.WriteString("(map")
	for _, entry := range m.Entries() {
		pair := entry.AsMapEntry()
		out.WriteString(" ")
		form(pair.Key(), out)
		out.WriteString(" ")
		form(pair.Value(), out)
	}
	out.WriteString(")")
}

func message(s ast.StructExpr, out *strings.Builder) {
	out.WriteString("(struct " + s.TypeName())
	for _, entry := range s.Fields() {
		field := entry.AsStructField()
		out.WriteString(" " + field.Name() + " ")
		form(field.Value(), out)
	}
	out.WriteString(")")
}

// form writes the form of e, as runner.zig writes the grammar's tree.
func form(e ast.Expr, out *strings.Builder) {
	switch e.Kind() {
	case ast.LiteralKind:
		literal(e.AsLiteral(), out)
	case ast.IdentKind:
		out.WriteString("n:" + e.AsIdent())
	case ast.SelectKind:
		out.WriteString("(. ")
		form(e.AsSelect().Operand(), out)
		out.WriteString(" " + e.AsSelect().FieldName() + ")")
	case ast.CallKind:
		call(e.AsCall(), out)
	case ast.ListKind:
		parts("list", e.AsList().Elements(), out)
	case ast.MapKind:
		entries(e.AsMap(), out)
	case ast.StructKind:
		message(e.AsStruct(), out)
	default:
		fmt.Fprintf(out, "(kind %v)", e.Kind())
	}
}

// oneLine is `message` with each control character a space: an error quotes the text it refuses,
// and the file holds one line for each text.
func oneLine(message string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, message)
}

func main() {
	if len(os.Args) != 2 {
		fail(fmt.Errorf("usage: reference <file>"))
	}
	file, err := os.Open(os.Args[1])
	if err != nil {
		fail(err)
	}
	defer file.Close()
	p, err := parser.NewParser()
	if err != nil {
		fail(err)
	}
	lines := bufio.NewScanner(file)
	lines.Buffer(make([]byte, 1<<20), 1<<26)
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	for lines.Scan() {
		text, err := decoded(lines.Text())
		if err != nil {
			fail(err)
		}
		tree, errs := p.Parse(common.NewTextSource(text))
		var line strings.Builder
		if len(errs.GetErrors()) != 0 {
			line.WriteString("! " + oneLine(errs.GetErrors()[0].Message))
		} else {
			form(tree.Expr(), &line)
		}
		fmt.Fprintln(out, line.String())
	}
	if err := lines.Err(); err != nil {
		fail(err)
	}
}
