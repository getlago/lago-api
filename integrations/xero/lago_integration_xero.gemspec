# frozen_string_literal: true

Gem::Specification.new do |spec|
  spec.name = "lago_integration_xero"
  spec.version = "0.1.0"
  spec.summary = "Xero integration of Lago"
  spec.authors = ["Lago"]
  spec.license = "AGPL-3.0"
  spec.required_ruby_version = ">= 3.3"
  spec.files = Dir["{app,config,lib}/**/*"]
  spec.require_paths = ["lib"]

  spec.add_dependency "railties", ">= 8.0"
end
