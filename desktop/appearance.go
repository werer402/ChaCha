package main

import (
	"image/color"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/canvas"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/theme"
	"fyne.io/fyne/v2/widget"
)

var (
	ink        = color.NRGBA{R: 26, G: 39, B: 62, A: 255}
	mutedInk   = color.NRGBA{R: 78, G: 94, B: 119, A: 255}
	surface    = color.NRGBA{R: 255, G: 255, B: 255, A: 255}
	accent     = color.NRGBA{R: 53, G: 67, B: 175, A: 255}
	tint       = color.NRGBA{R: 231, G: 235, B: 251, A: 255}
	background = color.NRGBA{R: 242, G: 245, B: 251, A: 255}
	navy       = color.NRGBA{R: 27, G: 41, B: 83, A: 255}
)

type chachaTheme struct{ fyne.Theme }

func (t chachaTheme) Color(name fyne.ThemeColorName, _ fyne.ThemeVariant) color.Color {
	switch name {
	case theme.ColorNameBackground:
		return background
	case theme.ColorNameForeground:
		return ink
	case theme.ColorNamePlaceHolder, theme.ColorNameDisabled:
		return mutedInk
	case theme.ColorNamePrimary:
		return accent
	case theme.ColorNameButton, theme.ColorNameInputBackground, theme.ColorNameMenuBackground, theme.ColorNameOverlayBackground:
		return surface
	case theme.ColorNameSelection, theme.ColorNameHover:
		return tint
	case theme.ColorNameSeparator, theme.ColorNameInputBorder:
		return color.NRGBA{R: 210, G: 219, B: 237, A: 255}
	default:
		return t.Theme.Color(name, theme.VariantLight)
	}
}

func (t chachaTheme) Size(name fyne.ThemeSizeName) float32 {
	switch name {
	case theme.SizeNamePadding:
		return 8
	case theme.SizeNameInnerPadding:
		return 10
	default:
		return t.Theme.Size(name)
	}
}

func tile(fill color.Color, radius float32, body fyne.CanvasObject) fyne.CanvasObject {
	bg := canvas.NewRectangle(fill)
	bg.CornerRadius = radius
	return container.NewStack(bg, container.NewPadded(body))
}

func display(text string, size float32, ink color.Color) *canvas.Text {
	label := canvas.NewText(text, ink)
	label.TextStyle.Bold = true
	label.TextSize = size
	return label
}

func primary(label string, action func()) *widget.Button {
	button := widget.NewButton(label, action)
	button.Importance = widget.HighImportance
	return button
}
