-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Compteur;
create table dbo.Compteur(Nom varchar(20) primary key, Valeur int not null);
insert dbo.Compteur values ('facture', 41);
declare @num int;
begin tran;
update dbo.Compteur set @num = Valeur = Valeur + 1 where Nom = 'facture';
-- insérer ici la facture numéro @num
commit;
select @num as Numero;
GO
