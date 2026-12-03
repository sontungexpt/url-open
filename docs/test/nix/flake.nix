{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.example.url = "gitlab:example/project";

  outputs = { self, nixpkgs, example }:
    { packages.x86_64-linux.default = nixpkgs#hello; };
}
