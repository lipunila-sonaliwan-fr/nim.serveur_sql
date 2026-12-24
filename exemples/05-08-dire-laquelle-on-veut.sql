-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @v int;
set @v = (select top (1) CommandeId from dbo.Commande
          where ClientId = 101 order by Jour desc, CommandeId desc);
select @v as Derniere;
GO
