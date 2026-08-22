# Policy Decision Point (PDP). Esta es la única fuente de verdad sobre
# "quién puede hacer qué" en toda la arquitectura — separada a propósito
# del proxy (PEP) y del IdP, tal como establece NIST SP 800-207.
#
# input llega desde opa-gateway con esta forma:
# {
#   "user":   "alice",
#   "email":  "alice@example.com",
#   "groups": ["public-users", "sensitive-users"],
#   "method": "GET",
#   "path":   "/sensitive/",
#   "host":   "app.localhost"
# }

package authz

default allow := false

# /public: cualquier usuario autenticado (ya lo validó oauth2-proxy antes
# de que la request llegue acá) puede leer.
allow if {
	input.method == "GET"
	startswith(input.path, "/public")
	input.user != ""
}

# /sensitive: sólo miembros del grupo "sensitive-users", y sólo en horario
# hábil. Esto demuestra verificación continua y consciente del contexto,
# no sólo "¿tenés una sesión válida?" una única vez al loguearte.
allow if {
	startswith(input.path, "/sensitive")
	"sensitive-users" in input.groups
	business_hours
}

# Zona horaria explícita: sin ella, time.clock() usa la del contenedor
# (indefinida/arbitraria), lo que vuelve la política impredecible entre
# distintos hosts Docker. UTC 6-22 ~ 03-19hs en Argentina (UTC-3); ajustar
# según la zona real de los usuarios.
business_hours if {
	clock := time.clock([time.now_ns(), "UTC"])
	clock[0] >= 6
	clock[0] < 22
}
