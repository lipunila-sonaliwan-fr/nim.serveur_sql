-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
drop table if exists dbo.Tarif;
create table dbo.Tarif(
    Achat decimal(9,2), Vente decimal(9,2), Devise char(3) default 'EUR');
insert dbo.Tarif(Vente, Achat) values (120, 80);
select Achat, Vente, Devise from dbo.Tarif;
GO
