-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop function if exists dbo.PortClient;
GO
create function dbo.PortClient(@c int) returns decimal(12,2) as
begin
    return (select sum(Port) from dbo.Commande where ClientId = @c);
end;
GO
-- AVANT
set statistics tree on;
GO
select ClientId, dbo.PortClient(ClientId) as Port
from dbo.Client;
GO
exec sp_atlas_conseils;
GO
-- APRES
select c.ClientId, o.Port
from dbo.Client c
left join (select ClientId, sum(Port) as Port from dbo.Commande group by ClientId) o
       on o.ClientId = c.ClientId;
GO
exec sp_atlas_conseils;
set statistics tree off;
GO
