import Foundation

FileHandle.standardError.write(Data("channel probe not built\n".utf8))
exit(EX_CONFIG)
