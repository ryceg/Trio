enum NocturneConfig {
    enum Config {
        static let urlKey = "NocturneConfig.url"
        static let tokenKey = "NocturneConfig.token"
    }
}

protocol NocturneConfigProvider: Provider {}
