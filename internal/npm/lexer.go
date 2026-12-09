package npm

import (
	"path"
	"strings"
)

// IncludeMatch represents one active `include <arg>;` directive found by the Nginx lexer.
type IncludeMatch struct {
	Start   int
	End     int
	Line    int
	Arg     string
	Snippet string
}

// StripIncludes scans Nginx config text using a character-level lexer (BOM-safe, quote/comment/multiline-safe)
// and removes active `include <arg>;` statements whose directory matches validDirs and basename is in targets.
func StripIncludes(content string, validDirs map[string]bool, targets map[string]bool) (string, []IncludeMatch) {
	bom := ""
	if strings.HasPrefix(content, "\ufeff") {
		bom = "\ufeff"
		content = content[len("\ufeff"):]
	}
	n := len(content)
	i := 0
	stmtReady := true
	var matches []IncludeMatch

	for i < n {
		ch := content[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			i++
			continue
		}
		if ch == '#' {
			nl := strings.IndexByte(content[i:], '\n')
			if nl < 0 {
				break
			}
			i += nl + 1
			continue
		}
		if ch == ';' || ch == '{' || ch == '}' {
			stmtReady = true
			i++
			continue
		}
		if ch == '"' || ch == '\'' {
			_, i = readNginxToken(content, i)
			stmtReady = false
			continue
		}
		tokStart := i
		tok, tokEnd := readNginxToken(content, i)
		if stmtReady && tok == "include" && tokEnd < n && isDelim(content[tokEnd]) {
			argPos := skipWSAndComments(content, tokEnd)
			if argPos < n && content[argPos] != ';' && content[argPos] != '{' && content[argPos] != '}' {
				argTok, afterArg := readNginxToken(content, argPos)
				semiPos := skipWSAndComments(content, afterArg)
				if argTok != "" && semiPos < n && content[semiPos] == ';' {
					semiEnd := semiPos + 1
					if isTargetInclude(argTok, validDirs, targets) {
						s, e := expandWholeLineSpan(content, tokStart, semiEnd)
						lineNo := strings.Count(content[:tokStart], "\n")
						matches = append(matches, IncludeMatch{
							Start:   s,
							End:     e,
							Line:    lineNo,
							Arg:     argTok,
							Snippet: "include " + argTok + ";",
						})
					}
					i = semiEnd
					stmtReady = true
					continue
				}
			}
		}
		if tokEnd > tokStart {
			i = tokEnd
		} else {
			i = tokStart + 1
		}
		stmtReady = false
	}

	if len(matches) == 0 {
		return bom + content, nil
	}
	var out strings.Builder
	prev := 0
	for _, m := range matches {
		s := m.Start
		if s < prev {
			s = prev
		}
		if s > prev {
			out.WriteString(content[prev:s])
		}
		if m.End > prev {
			prev = m.End
		}
	}
	if prev < n {
		out.WriteString(content[prev:])
	}
	return bom + out.String(), matches
}

func isDelim(c byte) bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '"' || c == '\'' || c == '#'
}

func skipWSAndComments(text string, pos int) int {
	n := len(text)
	for pos < n {
		c := text[pos]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			pos++
		} else if c == '#' {
			nl := strings.IndexByte(text[pos:], '\n')
			if nl < 0 {
				return n
			}
			pos += nl + 1
		} else {
			break
		}
	}
	return pos
}

func readNginxToken(text string, pos int) (string, int) {
	n := len(text)
	if pos >= n {
		return "", pos
	}
	c := text[pos]
	if c == '"' || c == '\'' {
		q := c
		j := pos + 1
		for j < n {
			if text[j] == '\\' && j+1 < n {
				j += 2
				continue
			}
			if text[j] == q {
				return text[pos : j+1], j + 1
			}
			j++
		}
		return text[pos:], n
	}
	j := pos
	for j < n && !strings.ContainsRune(" \t\r\n;{}#", rune(text[j])) {
		if text[j] == '\\' && j+1 < n {
			j += 2
			continue
		}
		j++
	}
	return text[pos:j], j
}

func isTargetInclude(rawArg string, validDirs, targets map[string]bool) bool {
	val := strings.TrimSpace(rawArg)
	if len(val) >= 2 && ((val[0] == '"' && val[len(val)-1] == '"') || (val[0] == '\'' && val[len(val)-1] == '\'')) {
		val = strings.TrimSpace(val[1 : len(val)-1])
	}
	if !strings.Contains(val, "/") {
		return false
	}
	dirPart := strings.TrimRight(path.Dir(val), "/")
	if dirPart == "" {
		dirPart = "/"
	}
	base := path.Base(val)
	if !validDirs[dirPart] {
		return false
	}
	return targets[base]
}

func expandWholeLineSpan(content string, tokStart, semiEnd int) (int, int) {
	n := len(content)
	ls := strings.LastIndexByte(content[:tokStart], '\n')
	lineHead := ls + 1
	onlyIndent := true
	for k := lineHead; k < tokStart; k++ {
		if content[k] != ' ' && content[k] != '\t' {
			onlyIndent = false
			break
		}
	}
	k := semiEnd
	for k < n && (content[k] == ' ' || content[k] == '\t') {
		k++
	}
	if k < n && content[k] == '#' {
		if nl := strings.IndexByte(content[k:], '\n'); nl >= 0 {
			k += nl
		} else {
			k = n
		}
	}
	eolEnd := k
	if eolEnd < n && content[eolEnd] == '\r' {
		eolEnd++
	}
	if eolEnd < n && content[eolEnd] == '\n' {
		eolEnd++
	}
	onlyAfter := k == n || content[k] == '\r' || content[k] == '\n'
	if onlyIndent && onlyAfter {
		return lineHead, eolEnd
	}
	endTrim := semiEnd
	for endTrim < n && (content[endTrim] == ' ' || content[endTrim] == '\t') {
		endTrim++
	}
	return tokStart, endTrim
}
