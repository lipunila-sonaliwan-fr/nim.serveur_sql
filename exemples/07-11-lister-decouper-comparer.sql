-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select Famille, string_agg(Reference, ', ') within group (order by Reference) as Articles
from dbo.Produit where ProduitId <= 9 group by Famille order by Famille;
select p.Reference, p.Prix
from string_split('REF-0003,REF-0007', ',') s
join dbo.Produit p on p.Reference = s.value order by p.Reference;
GO
