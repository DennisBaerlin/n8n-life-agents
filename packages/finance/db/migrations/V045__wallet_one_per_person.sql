-- Bargeld-Konto (wallet): je Person hoechstens ein aktives, NULL = gemeinsam (auch hoechstens eins).
-- Versioniert statt im Init: das Index-Praedikat braucht das Enum-Literal, und der Wert 'wallet' entsteht im Init
-- desselben Applies (ADD VALUE ist erst nach dessen Commit benutzbar). fn_create_account spiegelt die Regel
-- als {ok:false, code:'wallet_exists'}. Neue Kontoart, also kein Bestand, der den Index verletzen kann.
CREATE UNIQUE INDEX IF NOT EXISTS finance_accounts_wallet_person_uq
    ON finance.accounts ((coalesce(owner_person_id, '')))
    WHERE account_type = 'wallet' AND status = 'active';
