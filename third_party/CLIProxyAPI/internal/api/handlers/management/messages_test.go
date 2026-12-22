package management

import (
	"go/ast"
	"go/parser"
	"go/token"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// Every fixed error text in this package is one plain sentence, because the console and the
// apps show it as it is.
func TestErrorTextsArePlainSentences(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	check := func(set *token.FileSet, expr ast.Expr) {
		literal, ok := expr.(*ast.BasicLit)
		if !ok || literal.Kind != token.STRING {
			return
		}
		text, _ := strconv.Unquote(literal.Value)
		if text == "" || !strings.HasSuffix(text, ".") || text[0] < 'A' || text[0] > 'Z' {
			t.Errorf("%s: %q is not a plain sentence", set.Position(literal.Pos()), text)
		}
	}
	checked := 0
	for _, name := range files {
		if strings.HasSuffix(name, "_test.go") {
			continue
		}
		set := token.NewFileSet()
		file, errParse := parser.ParseFile(set, name, nil, 0)
		if errParse != nil {
			t.Fatal(errParse)
		}
		ast.Inspect(file, func(node ast.Node) bool {
			switch node := node.(type) {
			case *ast.KeyValueExpr:
				if key, ok := node.Key.(*ast.BasicLit); ok && key.Value == `"error"` {
					checked++
					check(set, node.Value)
				}
			case *ast.ValueSpec:
				for i, ident := range node.Names {
					if strings.HasSuffix(ident.Name, "Message") && i < len(node.Values) {
						checked++
						check(set, node.Values[i])
					}
				}
			}
			return true
		})
	}
	if checked < 100 {
		t.Fatalf("only %d error texts were checked", checked)
	}
}
