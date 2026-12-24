-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
with chaine as (
    select ClientId, ParrainId, 0 as Niveau from dbo.Client where ClientId = 4096
    union all
    select c.ClientId, c.ParrainId, h.Niveau + 1
    from chaine h join dbo.Client c on c.ClientId = h.ParrainId)
select ClientId, ParrainId, Niveau from chaine order by Niveau
option (maxrecursion 20);
GO
