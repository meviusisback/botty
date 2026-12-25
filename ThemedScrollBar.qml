import QtQuick
import QtQuick.Controls
import qs.Commons
import qs.Commons as Commons

// Theme-aware scrollbar for Botty's panel: a slim rounded thumb in the theme
// foreground ink (no track, no black system bar), brightening on hover and
// while dragged. Overlay behaviour: fades out when idle unless `active` is
// pinned true by the caller (the chat transcript keeps a quiet thumb visible).
ScrollBar {
  id: control

  readonly property color ink: Commons.Color.foreground
  readonly property bool isVertical: control.orientation === Qt.Vertical

  implicitWidth: isVertical ? Style.space(6) : 0
  implicitHeight: isVertical ? 0 : Style.space(6)
  minimumSize: 0.08
  padding: 0

  contentItem: Rectangle {
    implicitWidth: control.isVertical ? Style.space(6) : 0
    implicitHeight: control.isVertical ? 0 : Style.space(6)
    radius: Math.min(width, height) / 2
    color: control.pressed
      ? Qt.rgba(control.ink.r, control.ink.g, control.ink.b, 0.55)
      : (control.hovered
        ? Qt.rgba(control.ink.r, control.ink.g, control.ink.b, 0.38)
        : Qt.rgba(control.ink.r, control.ink.g, control.ink.b, 0.22))
    // Same visibility contract as the Controls Basic style: fade in while
    // scrolling/dragging/hovering or when the caller pins `active` (or the
    // policy is AlwaysOn); never draw when the content fits.
    opacity: control.size < 1.0
      && (control.active || control.pressed || control.hovered
          || control.policy === ScrollBar.AlwaysOn) ? 1.0 : 0.0
    Behavior on color { ColorAnimation { duration: 120 } }
    Behavior on opacity { NumberAnimation { duration: 160; easing.type: Easing.OutCubic } }
  }

  background: Item {}
}
