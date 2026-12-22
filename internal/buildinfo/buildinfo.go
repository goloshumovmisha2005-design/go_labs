package buildinfo

// Version и Revision задаются через -ldflags при выпуске.
// Значения по умолчанию используются только для локальной разработки.
var (
	Version  = "dev"
	Revision = "unknown"
)
