# INVALID / IGNORED CASES
module example.com/fixture

go 1.23

# VALID CASES
require github.com/pkg/errors v0.9.1

require (
    golang.org/x/tools v0.24.0
    github.com/stretchr/testify v1.9.0 // indirect
)
