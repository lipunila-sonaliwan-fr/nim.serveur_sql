-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
merge dbo.Stock with (holdlock) as c
using (values (2, 3), (3, 9)) as s(ProduitId, Quantite) on s.ProduitId = c.ProduitId
when matched then update set Quantite += s.Quantite
when not matched then insert (ProduitId, Quantite) values (s.ProduitId, s.Quantite)
output $action as Action, inserted.ProduitId, inserted.Quantite;
GO
