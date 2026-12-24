-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
begin tran;
insert dbo.Commande(CommandeId, ClientId, Jour, Statut, Port)
values (900001, 42, '20270101', 'NOUVELLE', 0);
exec dbo.Commande_annuler 900001;
select case when Statut = 'ANNULEE' then 'réussi' else 'ÉCHEC' end as Essai
from dbo.Commande where CommandeId = 900001;
rollback;
GO
