-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop function if exists dbo.VentesMulti; drop function if exists dbo.VentesLigne;
GO
create function dbo.VentesMulti() returns @t table(ClientId int, CommandeId int) as
begin
    insert @t select ClientId, CommandeId from dbo.Commande;
    return;
end;
GO
create function dbo.VentesLigne() returns table as
return select ClientId, CommandeId from dbo.Commande;
GO
-- AVANT
set statistics tree on;
GO
select CommandeId from dbo.VentesMulti() where ClientId = 101;
GO
exec sp_atlas_conseils;
GO
-- APRES
select CommandeId from dbo.VentesLigne() where ClientId = 101;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
