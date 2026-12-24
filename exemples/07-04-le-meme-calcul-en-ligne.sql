-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
create or alter function dbo.PortDe(@c int) returns table as
return select sum(Port) as Port, count(*) as Nb from dbo.Commande where ClientId = @c;
GO
select top (3) c.ClientId, p.Port, p.Nb
from dbo.Client c cross apply dbo.PortDe(c.ClientId) p
order by p.Port desc, c.ClientId;
GO
