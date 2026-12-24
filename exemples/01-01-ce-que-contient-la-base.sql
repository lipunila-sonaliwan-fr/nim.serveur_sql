-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select 'Client' as [Table], count(*) as Lignes from dbo.Client
union all select 'Produit', count(*) from dbo.Produit
union all select 'Commande', count(*) from dbo.Commande
union all select 'Ligne', count(*) from dbo.Ligne
union all select 'Nombre', count(*) from dbo.Nombre;
GO
