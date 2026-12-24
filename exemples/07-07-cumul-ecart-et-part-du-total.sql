-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select CommandeId, Port,
       sum(Port) over (order by CommandeId rows unbounded preceding)     as Cumul,
       Port - lag(Port) over (order by CommandeId)                       as Ecart,
       cast(100 * Port / sum(Port) over () as decimal(5,1))              as Pourcent
from dbo.Commande where ClientId = 101 and CommandeId <= 40000
order by CommandeId;
GO
