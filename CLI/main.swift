import Foundation
import OxtunCLI

exit(runCLI(arguments: Array(CommandLine.arguments.dropFirst()), environment: .live()))
