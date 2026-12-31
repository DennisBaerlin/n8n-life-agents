# lifeagents: Konfiguration für deinen Reverse Proxy (Caddy). Von außen erreichbar ist nur die
# Übersicht, alles andere antwortet mit 404. Caddy holt das HTTPS-Zertifikat selbst.

@@SITE_ADDRESS@@ {
	# >>> lifeagents-webhooks (dieser Block ist zugleich der Einfüge-Baustein für einen bestehenden Proxy)
	@lifeagents path @@PUBLIC_PATHS@@
	handle @lifeagents {
		reverse_proxy @@N8N_UPSTREAM@@
	}
	# <<< lifeagents-webhooks

	# Alles andere bleibt von außen gesperrt.
	handle {
		respond "Not Found" 404
	}
}
