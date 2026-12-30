// Every colour, gap and type size in the app. Change the look here.
import SwiftUI
enum T {
  static let buttonFill = Color(red: 118 / 255, green: 220 / 255, blue: 56 / 255)
  static let buttonInk = Color(red: 9 / 255, green: 44 / 255, blue: 5 / 255)
  static let fill = Color(red: 118 / 255, green: 220 / 255, blue: 56 / 255)
  static let fillForeground = Color(red: 9 / 255, green: 44 / 255, blue: 5 / 255)
  static let background = Color(red: 0 / 255, green: 0 / 255, blue: 0 / 255)
  static let surface = Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255)
  static let surfaceSecondary = Color(red: 38 / 255, green: 38 / 255, blue: 40 / 255)
  static let text = Color(red: 255 / 255, green: 255 / 255, blue: 255 / 255)
  static let textSecondary = Color(red: 152 / 255, green: 152 / 255, blue: 159 / 255)
  static let divider = Color(red: 44 / 255, green: 44 / 255, blue: 46 / 255)
  static let disabled = Color(red: 44 / 255, green: 44 / 255, blue: 46 / 255)
  static let disabledText = Color(red: 110 / 255, green: 110 / 255, blue: 115 / 255)
  static let warning = Color(red: 245 / 255, green: 168 / 255, blue: 63 / 255)
  static let error = Color(red: 255 / 255, green: 107 / 255, blue: 102 / 255)
  static let xs: CGFloat = 4
  static let sm: CGFloat = 8
  static let smd: CGFloat = 12
  static let rowInset: CGFloat = 14
  static let md: CGFloat = 16
  static let lg: CGFloat = 24
  static let xl: CGFloat = 32
  static let xxl: CGFloat = 48
  static let radiusSm: CGFloat = 10
  static let radiusMd: CGFloat = 14
  static let radiusLg: CGFloat = 16
  static let radiusXl: CGFloat = 22
  static let radiusFull: CGFloat = 9999
  static let buttonHeight: CGFloat = 56
  static let rowTitle: CGFloat = 17
  struct Style { let size, line, tracking: CGFloat }
  static let titleStyle = Style(size: 28, line: 36, tracking: -0.5)
  static let subtitleStyle = Style(size: 20, line: 28, tracking: -0.3)
  static let bodyStyle = Style(size: 16, line: 24, tracking: -0.15)
  static let bodySmallStyle = Style(size: 14, line: 20, tracking: -0.1)
  static let trackerStyle = Style(size: 15, line: 22, tracking: -0.1)
  static let captionStyle = Style(size: 12, line: 16, tracking: 0)
  static let displayStyle = Style(size: 40, line: 44, tracking: -0.8)
  static let figureStyle = Style(size: 56, line: 60, tracking: -1)
}
