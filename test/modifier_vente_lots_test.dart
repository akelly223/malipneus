import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mali_pneus/core/services/stock_lot_service.dart';
import 'package:mali_pneus/data/local/database.dart';
import 'package:mali_pneus/data/repositories/commercial_document_repository_impl.dart';
import 'package:mali_pneus/domain/entities/document_input.dart';
import 'package:mali_pneus/domain/entities/document_type.dart';

/// Spécifique MaliPneus : la modification d'une vente non comptabilisée
/// doit garder cohérents les lots FIFO (reliquats + consommations
/// rattachées aux nouvelles lignes) et recalculer la commission du
/// commercial ; elle est refusée si la commission a déjà été réglée.
void main() {
  late AppDatabase db;
  late CommercialDocumentRepositoryImpl repo;
  late int storeId;
  late int userId;
  late int pneu; // 50 000 FCFA, lot de 10 à 30 000
  late int jante; // 20 000 FCFA, lot de 10 à 12 000
  late int vendeurId;

  Future<int> creerArticleAvecLot(String code, double prix, double cout) async {
    final id = await db.into(db.articles).insert(
          ArticlesCompanion.insert(code: code, nom: code, prixVente: prix),
        );
    await db.articlesDao
        .adjustStock(articleId: id, storeId: storeId, delta: 10);
    await StockLotService(db).enregistrerEntree(
        articleId: id, storeId: storeId, quantite: 10, coutUnitaire: cout);
    return id;
  }

  Future<double> reliquat(int articleId) async {
    final lots = await db.stockLotsDao.getLotsDisponibles(articleId, storeId);
    return lots.fold<double>(0, (s, l) => s + l.quantiteRestante);
  }

  DocumentLigneInput ligne(int articleId, double qte) => DocumentLigneInput(
        articleId: articleId,
        articleCode: articleId == pneu ? 'PNEU' : 'JANTE',
        articleNom: articleId == pneu ? 'Pneu' : 'Jante',
        quantite: qte,
        prixUnitaireHt: articleId == pneu ? 50000 : 20000,
        tauxTva: 0,
      );

  DocumentInput vente(List<DocumentLigneInput> lignes) => DocumentInput(
        type: DocumentType.facture,
        storeId: storeId,
        dateDocument: DateTime.now(),
        lignes: lignes,
        createdById: userId,
        createdByNom: 'Vendeur',
        vendeurEmployeeId: vendeurId,
      );

  setUp(() async {
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    repo = CommercialDocumentRepositoryImpl(db);
    storeId =
        await db.into(db.stores).insert(StoresCompanion.insert(nom: 'Garage'));
    userId = await db.into(db.users).insert(UsersCompanion.insert(
        nom: 'Admin', login: 'admin', motDePasseHash: 'x', role: 'admin'));
    final posteId = await db
        .into(db.jobPositions)
        .insert(JobPositionsCompanion.insert(nom: 'Commercial test'));
    vendeurId = await db.into(db.employees).insert(EmployeesCompanion.insert(
        nom: 'Diarra',
        prenom: 'Awa',
        posteId: posteId,
        dateEmbauche: DateTime(2025)));
    await db
        .into(db.commissionConfigs)
        .insert(CommissionConfigsCompanion.insert(
          employeeId: vendeurId,
          typeCommission: 'fixe',
          montantFixeParPneu: const Value(1000),
        ));
    pneu = await creerArticleAvecLot('PNEU', 50000, 30000);
    jante = await creerArticleAvecLot('JANTE', 20000, 12000);
  });

  tearDown(() => db.close());

  Future<int> venteInitiale() => repo.creerVenteRapide(
        vente([ligne(pneu, 4), ligne(jante, 2)]),
        montantPayeInitial: 240000,
        modePaiementInitial: 'especes',
        userId: userId,
        userNom: 'Admin',
      );

  test('lots et commission restent cohérents après modification', () async {
    final id = await venteInitiale();
    expect(await reliquat(pneu), 6);
    expect(await reliquat(jante), 8);

    // Retire les jantes, passe les pneus de 4 à 5.
    final aRendre = await repo.modifierVente(id, vente([ligne(pneu, 5)]),
        userId: userId, userNom: 'Admin');
    expect(aRendre, 0); // nouveau total 250 000 > 240 000 payés

    expect(await reliquat(pneu), 5);
    expect(await reliquat(jante), 10);
    expect(await db.articlesDao.getStockForArticleInStore(pneu, storeId), 5);

    final lignes = await db.commercialDocumentsDao.getLignesDuDocument(id);
    expect(lignes, hasLength(1));
    // Commission recalculée : 5 pneus × 1 000.
    expect(lignes.single.commissionMontant, 5000);

    // Toutes les consommations pointent vers la nouvelle ligne.
    final conso = await db.stockLotsDao
        .getConsumptionsForDocumentLines([lignes.single.id]);
    expect(conso.fold<double>(0, (s, c) => s + c.quantite), 5);
    final toutes = await db.select(db.stockLotConsumptions).get();
    expect(toutes.fold<double>(0, (s, c) => s + c.quantite), 5);
  });

  test('commission déjà réglée : modification refusée', () async {
    final id = await venteInitiale();
    final settlementId = await db
        .into(db.commissionSettlements)
        .insert(CommissionSettlementsCompanion.insert(
          employeeId: vendeurId,
          periodeDebut: DateTime(2026),
          periodeFin: DateTime(2026, 12),
          datePaiement: DateTime.now(),
          payeParUserId: userId,
        ));
    await (db.update(db.documentLines)..where((l) => l.documentId.equals(id)))
        .write(DocumentLinesCompanion(
            commissionSettlementId: Value(settlementId)));

    await expectLater(
      repo.modifierVente(id, vente([ligne(pneu, 1)]),
          userId: userId, userNom: 'Admin'),
      throwsA(isA<Exception>()),
    );
    expect(await reliquat(pneu), 6);
  });
}
