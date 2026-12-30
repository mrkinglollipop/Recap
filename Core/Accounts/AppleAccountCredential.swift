import Foundation

struct AppleAccountCredential { let user: String; let identityToken: String; let authorizationCode: String }
enum AppleAccountState { case authorized, revoked, notFound, transferred }
