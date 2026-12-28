package kiro

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"image"
	"image/color"
	_ "image/gif"
	"image/jpeg"
	_ "image/png"
	"io"
	"math"
	"os/exec"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
)

const (
	maxEncodedAttachment = 40_000_000
	maxImagePixels       = 50_000_000
	maxImageDimension    = 1568
)

var (
	errImageSource  = errors.New("Kiro can only read attached PNG, JPEG, GIF or WebP images. Attach the image itself instead of a link.")
	errImageDecode  = errors.New("An attached image could not be decoded. Reattach it as PNG or JPEG.")
	errImageSize    = errors.New("The attached image is too large for Kiro. Attach a smaller one.")
	errDocumentLong = errors.New("The attached document is too long for Kiro. Attach only the pages you need.")
)

func decodeBase64(encoded string) ([]byte, error) {
	return base64.StdEncoding.DecodeString(strings.Join(strings.Fields(encoded), ""))
}

func translateImage(block object, maxBytes int) (Image, error) {
	source, _ := block["source"].(object)
	encoded := text(source["data"])
	if text(source["type"]) != "base64" || len(encoded) > maxEncodedAttachment {
		return Image{}, errImageSource
	}
	switch strings.ToLower(text(source["media_type"])) {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
	default:
		return Image{}, errImageSource
	}
	data, err := decodeBase64(encoded)
	if err != nil {
		return Image{}, errImageSource
	}
	config, format, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || config.Width <= 0 || config.Height <= 0 {
		return Image{}, errImageDecode
	}
	if config.Width > maxImagePixels/config.Height {
		return Image{}, errImageSize
	}
	longest := max(config.Width, config.Height)
	if longest <= maxImageDimension && len(data) <= maxBytes && format != "webp" {
		return Image{Format: format, Source: ImageSource{Bytes: base64.StdEncoding.EncodeToString(data)}}, nil
	}
	decoded, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return Image{}, errImageDecode
	}
	for _, dimension := range []int{maxImageDimension, 1280, 1024, 768, 512, 256} {
		scale := min(1, float64(dimension)/float64(longest))
		bounds := image.Rect(0, 0, max(1, int(math.Round(float64(config.Width)*scale))), max(1, int(math.Round(float64(config.Height)*scale))))
		canvas := image.NewRGBA(bounds)
		draw.Draw(canvas, bounds, image.NewUniform(color.White), image.Point{}, draw.Src)
		draw.CatmullRom.Scale(canvas, bounds, decoded, decoded.Bounds(), draw.Over, nil)
		var output bytes.Buffer
		if err = jpeg.Encode(&output, canvas, &jpeg.Options{Quality: 80}); err != nil {
			return Image{}, errImageDecode
		}
		if output.Len() <= maxBytes {
			return Image{Format: "jpeg", Source: ImageSource{Bytes: base64.StdEncoding.EncodeToString(output.Bytes())}}, nil
		}
	}
	return Image{}, errImageSize
}

func documentText(block object) (string, error) {
	source, _ := block["source"].(object)
	var body string
	switch text(source["type"]) {
	case "text":
		body = text(source["data"])
	case "content":
		body = joinText(source["content"])
	case "base64":
		encoded := text(source["data"])
		if len(encoded) > maxEncodedAttachment {
			return "", errDocumentLong
		}
		data, err := decodeBase64(encoded)
		if err != nil {
			return "", errors.New("The attached document is damaged. Attach it again.")
		}
		mime := strings.ToLower(text(source["media_type"]))
		switch {
		case mime == "application/pdf":
			if body, err = pdfText(data); err != nil {
				return "", err
			}
		case strings.HasPrefix(mime, "text/") && utf8.Valid(data):
			body = string(data)
		default:
			return "", errors.New("Kiro cannot read this type of document. Attach a PDF or plain text.")
		}
	default:
		return "", errors.New("Kiro cannot open linked documents. Attach the PDF or its text instead.")
	}
	if strings.TrimSpace(body) == "" {
		return "", errors.New("The attached document has no readable text, so it may be a scan. Attach its pages as images instead.")
	}
	if len(body) > MaxRequestBytes {
		return "", errDocumentLong
	}
	title := text(block["title"])
	if title != "" {
		title = ": " + title
	}
	return fmt.Sprintf("[Attached document%s]\n%s\n[End of document]", title, body), nil
}

func pdfText(data []byte) (string, error) {
	binary, err := exec.LookPath("pdftotext")
	if err != nil {
		return "", errors.New("Reading PDFs for Kiro needs pdftotext. Install poppler-utils on the VibeRouter server.")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, binary, "-q", "-enc", "UTF-8", "-", "-")
	command.Stdin = bytes.NewReader(data)
	output, err := command.StdoutPipe()
	if err != nil {
		return "", err
	}
	if err = command.Start(); err != nil {
		return "", err
	}
	body, errRead := io.ReadAll(io.LimitReader(output, MaxRequestBytes+1))
	if len(body) > MaxRequestBytes {
		cancel()
		_ = command.Wait()
		return "", errDocumentLong
	}
	if errWait := command.Wait(); errWait != nil || errRead != nil {
		return "", errors.New("The attached PDF is damaged or protected by a password. Attach an unlocked copy.")
	}
	return strings.ToValidUTF8(strings.ReplaceAll(string(body), "\f", "\n"), ""), nil
}

func toolResultText(raw any, imageBudget int) (string, []Image) {
	if plain, ok := raw.(string); ok {
		return plain, nil
	}
	blocks, ok := raw.([]any)
	if !ok {
		return jsonText(raw), nil
	}
	var images []Image
	parts := make([]string, 0, len(blocks))
	for _, block := range objects(blocks) {
		switch text(block["type"]) {
		case "image":
			translated, err := translateImage(block, imageBudget)
			if err != nil {
				parts = append(parts, "[Image left out: "+err.Error()+"]")
				continue
			}
			images = append(images, translated)
			parts = append(parts, "[Image attached]")
		case "document":
			document, err := documentText(block)
			if err != nil {
				document = "[Document left out: " + err.Error() + "]"
			}
			parts = append(parts, document)
		case "search_result":
			parts = append(parts, searchResultText(block))
		default:
			if value, isText := block["text"].(string); isText {
				parts = append(parts, value)
			} else if value, isText = block["content"].(string); isText {
				parts = append(parts, value)
			} else {
				parts = append(parts, jsonText(block))
			}
		}
	}
	return strings.Join(parts, "\n"), images
}

func searchResultText(block object) string {
	return joinNonEmpty("\n", text(block["title"]), text(block["source"]), joinText(block["content"]))
}

func jsonText(raw any) string {
	if raw == nil {
		return ""
	}
	data, _ := Marshal(raw)
	return string(data)
}

func countImages(content any) int {
	count := 0
	for _, block := range objects(content) {
		if text(block["type"]) == "image" {
			count++
		} else {
			count += countImages(block["content"])
		}
	}
	return count
}
