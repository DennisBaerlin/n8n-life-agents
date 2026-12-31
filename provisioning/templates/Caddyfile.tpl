# lifeagents: Konfiguration für deinen Reverse Proxy (Caddy). Von außen erreichbar sind nur die
# Telegram-/Webhook-Pfade, alles andere antwortet mit 404. Caddy holt das HTTPS-Zertifikat selbst.

@@SITE_ADDRESS@@ {
	# >>> lifeagents-webhooks (dieser Block ist zugleich der Einfüge-Baustein für einen bestehenden Proxy)
	# Gebraucht wird nur /webhook/* (die Übersicht); auf den beiden anderen Pfaden antwortet der Assistent mit 404.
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
