# VALID CASES
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.example.url = "gitlab:example/project";
  inputs.sourcehut.url = "sourcehut:~example/project";

  outputs = { self, nixpkgs, example }:
    # Install target: nixpkgs#hello
    { packages.x86_64-linux.default = nixpkgs.legacyPackages.x86_64-linux.hello; };
# INVALID / IGNORED CASE: ordinary local Nix identifiers are not references.
