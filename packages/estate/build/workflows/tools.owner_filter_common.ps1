#Requires -Version 7.6
# Geteilter Bau-Helfer der Register-Werkzeuge set_/delete_. Dot-gesourct von build.ps1.

# "Wessen Eintrag?" (Eingabe owner_person: leer = alle, 'household' = nur Haushalts-Eintraege, sonst ein Mitglied). Liefert die
# drei Knoten (Resolve Person -> Person invalid? -> Person unresolved), OwnerId = JS-Ausdruck fuer den Resolver-Parameter
# owner_person_id, Lines = die Karten-Zeile mit der Person, Conns = die Kanten bis zum Resolver des Werkzeugs.
function New-EstateOwnerFilter {
    param([Parameter(Mandatory)][string]$ResolveNode)
    $isHousehold = "String(`$('Start').item.json.owner_person || '').trim().toLowerCase() === 'household'"
    $fullName = "`$('Resolve Person').item.json.full_name"
    @{
        OwnerId = "($isHousehold ? 'household' : `$('Resolve Person').item.json.person_id)"
        Nodes = @(
            (Build-ResolvePerson 'Resolve Person' @(220, 360) 'owner_person')
            (Build-If 'Person invalid?' @(440, 360) `
                "={{ !!`$('Start').item.json.owner_person && !($isHousehold) && `$('Resolve Person').item.json.hit_count !== 1 }}" 'true' 'equals' 'boolean')
            (Build-ToolError 'Person unresolved' @(660, 420) `
                "=The person '{{ `$('Start').item.json.owner_person }}' could not be uniquely resolved. Ask which household member, or pass 'household' for the shared entry.")
        )
        Lines = @(
            (New-HitlLine 'core.label.person' $fullName -If $fullName)
            (New-HitlLine 'core.label.person' "'estate.value.household'" -Kind key -If $isHousehold)
        )
        Conns = [ordered]@{
            'Start'           = @{ main = @( ,@( E 'Resolve Person' ) ) }
            'Resolve Person'  = @{ main = @( ,@( E 'Person invalid?' ) ) }
            'Person invalid?' = @{ main = @( @( E 'Person unresolved' ), @( E $ResolveNode ) ) }
        }
    }
}
