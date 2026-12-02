import Foundation

FileHandle.standardError.write(Data("agent fixture not built\n".utf8))
exit(EX_CONFIG)
